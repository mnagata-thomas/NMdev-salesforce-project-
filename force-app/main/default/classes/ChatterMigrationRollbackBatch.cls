/**
 * ChatterMigrationRollbackBatch
 *
 * Chatter移行（ChatterMigrationStep1〜Step3）を取り消し、移行元取引先（セカンダリ）の
 * 状態に戻す。「意図しないマージのChatter移行」を安全に巻き戻すためのリリース機能。
 *
 * 【復元範囲】
 *  1. FeedItem      : プライマリ側の新FeedItemの内容で、移行元取引先にFeedItemを再作成
 *  2. FeedComment   : 新FeedItem配下のコメントを階層構造（ThreadParentId）ごと再作成
 *  3. FeedAttachment: FeedItem／FeedComment 両方の添付を再作成
 *  4. Event         : ChatterId__c / WhatId / Destination__c を移行元側に戻す
 *  5. Account       : ChatterMigrated__c=false、MergeCRM__c=null（Schedulerの再ピック防止）
 *                     プライマリの ChatterMigratedAccountNumber__c を再集計
 *
 * 【Step3完了／未完了の分岐】
 *  - Step3Complete__c = true  : 旧FeedItemは削除済み → 再作成が必要
 *  - Step3Complete__c = false : 旧FeedItemが残存 → 再作成は不要（新FeedItemを消すだけ）
 *                                ただし Step1.5 でEventは付け替え済みの可能性があるため
 *                                Event は旧FeedItemId に戻す
 *
 * 【処理順序の制約（最重要）】
 *  新FeedItemを削除すると配下のFeedComment／FeedAttachmentもカスケード削除されるため、
 *  「新側の内容を全て読み取り、復元し終えてから」削除する。順序を変えると復元不能になる。
 *
 * 【冪等性】
 *  - start は RolledBack__c = false で絞るため、完了済みログは再実行で対象外。
 *  - 復元に失敗したログは RolledBack__c=false のまま RollbackError__c に理由を残す。
 *    再実行時は RestoredFeedItemId__c の有無で二重復元を防ぐ。
 *  - 復元できなかった新FeedItemは削除しない（データを失わない側に倒す）。
 *
 * 【運用手順（R3。Scheduler は停止しない）】
 *  1. LWC / 匿名Apex から ChatterMigrationRollbackWaiter.requestForLog(logId) を呼ぶ
 *       → 移行元・移行先に ChatterRollbackInProgress__c = true が立ち、
 *         Scheduler の候補検出とセルフヒーリングから外れる。
 *       → 実行中の移行バッチが無くなるまで待ってから本バッチが起動する。
 *  2. ChatterMigrationLog__c の RolledBack__c / RollbackError__c /
 *     RollbackAttemptCount__c を確認する。
 *  3. 必要ならマージ設定をやり直す。Scheduler は止めていないので再開操作は不要。
 *
 *  【Scheduler を停止しない理由】
 *   停止忘れによる再開漏れを避けるため。競合は
 *   ①ChatterRollbackInProgress__c によるレコード単位の除外
 *   ②Scheduler の二重起動ガード（実行中バッチ＋待機ジョブの CronTrigger）
 *   の2段で防ぐ（差分仕様書 5.3(3)(4)）。
 *
 * 【前提権限】
 *  CreatedById / CreatedDate を復元するため、実行ユーザーに「監査項目の作成」権限が必要。
 */
public class ChatterMigrationRollbackBatch implements Database.Batchable<SObject>, Database.Stateful {
  /** 対象の指定方法 */
  public enum Mode {
    BY_SOURCE_ACCOUNT,
    BY_FEED_ITEM_ID,
    BY_SOURCE_AND_TARGET
  }

  /** 起動条件を満たさないときに投げる。呼び出し側（LWC）が理由を利用者に見せる。 */
  public class ChatterMigrationRollbackException extends Exception {
  }

  /** 通知メールのフェーズ名 */
  private static final String PHASE = 'Chatter移行のロールバック';

  /**
   * 推奨スコープサイズ。
   * 1ログ = 1投稿だが、コメント・添付の再作成でDML行数が膨らむため小さめにする。
   */
  public static final Integer DEFAULT_SCOPE = 50;

  // 【重要】このフィールドを mode という名前にしてはいけない。
  // Apex は大文字小文字を区別しないため、インスタンスフィールド mode が
  // 列挙型 Mode を隠してしまい、Mode.BY_FEED_ITEM_ID 等の参照が
  // 「Static field cannot be referenced from a non static context」になる。
  private Mode runMode;
  private Set<String> keys;

  // BY_SOURCE_AND_TARGET のときだけ使う。
  // 移行元だけで絞ると、プライマリを転用した取引先（本番実測10件）で
  // 別の移行先のログまで巻き戻ってしまうため、ペアで絞る。
  private Id filterSourceAccountId;
  private Id filterTargetAccountId;

  // === Stateful: finish でまとめて後処理するために全バッチ分を保持 ===
  private Set<Id> touchedSourceAccountIds = new Set<Id>();
  private Set<Id> touchedTargetAccountIds = new Set<Id>();
  private Integer successCount = 0;
  private Integer failureCount = 0;
  // 失敗をまとめて R1 の通知に渡す
  private ChatterMigrationNotifier.Collector rollbackErrors = new ChatterMigrationNotifier.Collector();

  // ------------------------------------------------------------------
  // 起動インターフェース
  // ------------------------------------------------------------------

  private ChatterMigrationRollbackBatch(Mode m, Set<String> k) {
    this.runMode = m;
    this.keys = (k == null) ? new Set<String>() : k;
  }

  /**
   * 旧シグネチャ互換：旧FeedItem ID（テキスト）指定。
   * 既存の呼び出し・テストを壊さないために残している。
   */
  public ChatterMigrationRollbackBatch(Set<String> oldFeedItemIds) {
    this(Mode.BY_FEED_ITEM_ID, oldFeedItemIds);
  }

  /** 【推奨】移行元取引先（セカンダリ）単位でロールバックする */
  public static ChatterMigrationRollbackBatch forSourceAccounts(
    Set<Id> sourceAccountIds
  ) {
    Set<String> k = new Set<String>();
    if (sourceAccountIds != null) {
      for (Id i : sourceAccountIds) {
        if (i != null)
          k.add(String.valueOf(i));
      }
    }
    return new ChatterMigrationRollbackBatch(Mode.BY_SOURCE_ACCOUNT, k);
  }

  /** セカンダリ側のCRMコード指定でロールバックする（運用で一番使いやすい経路） */
  public static ChatterMigrationRollbackBatch forCrmCodes(
    Set<String> crmCodes
  ) {
    Set<Id> accIds = new Set<Id>();
    if (crmCodes != null && !crmCodes.isEmpty()) {
      for (Account a : [SELECT Id FROM Account WHERE CrmCode__c IN :crmCodes]) {
        accIds.add(a.Id);
      }
    }
    return forSourceAccounts(accIds);
  }

  /** 旧FeedItem ID 指定でロールバックする */
  public static ChatterMigrationRollbackBatch forFeedItemIds(
    Set<String> oldFeedItemIds
  ) {
    return new ChatterMigrationRollbackBatch(
      Mode.BY_FEED_ITEM_ID,
      oldFeedItemIds
    );
  }

  /**
   * 【R3・推奨】移行元・移行先のペアでロールバックする。
   *
   * 通常は 1セカンダリ → 1プライマリ だが、プライマリを転用した取引先では
   * 同一の移行元に対して移行先が異なるログが混在しうる（本番実測10件）。
   * 移行元だけで絞ると意図しない分まで巻き戻るため、ペアで絞る。
   */
  public static ChatterMigrationRollbackBatch forSourceAndTarget(
    Id sourceAccountId,
    Id targetAccountId
  ) {
    ChatterMigrationRollbackBatch b = new ChatterMigrationRollbackBatch(
      Mode.BY_SOURCE_AND_TARGET,
      new Set<String>()
    );
    b.filterSourceAccountId = sourceAccountId;
    b.filterTargetAccountId = targetAccountId;
    return b;
  }

  /**
   * 【R3・LWC からの起動経路】ログ1件を起点に、その（移行元・移行先）ペアの
   * 未ロールバックのログを対象にする。
   *
   * 移行元が未設定のログは復元先が無いため、ここで止めて理由を返す。
   * 「実行してから RollbackError__c を見る」のではなく、起動前に分かるものは起動前に返す。
   */
  public static ChatterMigrationRollbackBatch forLog(Id logId) {
    if (logId == null) {
      throw new ChatterMigrationRollbackException(
        'ログIdが指定されていません。'
      );
    }
    List<ChatterMigrationLog__c> logs = [
      SELECT Id, SourceAccount__c, TargetAccount__c
      FROM ChatterMigrationLog__c
      WHERE Id = :logId
      LIMIT 1
    ];
    if (logs.isEmpty()) {
      throw new ChatterMigrationRollbackException(
        '指定された移行ログが見つかりません。ログId=' + logId
      );
    }
    if (logs[0].SourceAccount__c == null) {
      throw new ChatterMigrationRollbackException(
        '移行元取引先が設定されていないため復元できません（マージ済みの可能性があります）。ログId=' +
        logId
      );
    }
    return forSourceAndTarget(
      logs[0].SourceAccount__c,
      logs[0].TargetAccount__c
    );
  }

  /** ワンライナー起動：セカンダリ取引先ID指定 */
  public static Id runForSourceAccounts(Set<Id> sourceAccountIds) {
    setRollbackInProgress(resolveAffectedAccountIds(sourceAccountIds), true);
    return Database.executeBatch(
      forSourceAccounts(sourceAccountIds),
      DEFAULT_SCOPE
    );
  }

  /** ワンライナー起動：セカンダリCRMコード指定 */
  public static Id runForCrmCodes(Set<String> crmCodes) {
    Set<Id> accIds = new Set<Id>();
    if (crmCodes != null && !crmCodes.isEmpty()) {
      for (Account a : [SELECT Id FROM Account WHERE CrmCode__c IN :crmCodes]) {
        accIds.add(a.Id);
      }
    }
    return runForSourceAccounts(accIds);
  }

  // ------------------------------------------------------------------
  // ChatterRollbackInProgress__c の操作（R3）
  // ------------------------------------------------------------------

  /**
   * 移行元 Account Id 群から、フラグを立てるべき取引先（移行元＋移行先）を解決する。
   *
   * 起動時点では移行先が未確定なので、未ロールバックのログから引く
   * （差分仕様書 5.3(4)）。
   */
  public static Set<Id> resolveAffectedAccountIds(Set<Id> sourceAccountIds) {
    Set<Id> result = new Set<Id>();
    if (sourceAccountIds == null || sourceAccountIds.isEmpty()) {
      return result;
    }
    for (Id i : sourceAccountIds) {
      if (i != null)
        result.add(i);
    }
    for (ChatterMigrationLog__c log : [
      SELECT SourceAccount__c, TargetAccount__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c IN :sourceAccountIds AND RolledBack__c = FALSE
    ]) {
      if (log.SourceAccount__c != null)
        result.add(log.SourceAccount__c);
      if (log.TargetAccount__c != null)
        result.add(log.TargetAccount__c);
    }
    return result;
  }

  /** ログ1件を起点に、フラグを立てるべき取引先（移行元＋移行先）を解決する。 */
  public static Set<Id> resolveAffectedAccountIdsForLog(Id logId) {
    Set<Id> result = new Set<Id>();
    if (logId == null)
      return result;
    for (ChatterMigrationLog__c log : [
      SELECT SourceAccount__c, TargetAccount__c
      FROM ChatterMigrationLog__c
      WHERE Id = :logId
      LIMIT 1
    ]) {
      if (log.SourceAccount__c != null)
        result.add(log.SourceAccount__c);
      if (log.TargetAccount__c != null)
        result.add(log.TargetAccount__c);
    }
    return result;
  }

  /**
   * ChatterRollbackInProgress__c を一括で切り替える。
   *
   * 値が既に同じレコードは DML しない（LastModifiedDate をむやみに動かさない）。
   *
   * @return 実際に更新した件数
   */
  public static Integer setRollbackInProgress(
    Set<Id> accountIds,
    Boolean inProgress
  ) {
    if (accountIds == null || accountIds.isEmpty())
      return 0;
    Boolean target = (inProgress == true);
    List<Account> toUpdate = new List<Account>();
    for (Account a : [
      SELECT Id, ChatterRollbackInProgress__c
      FROM Account
      WHERE Id IN :accountIds
    ]) {
      if (a.ChatterRollbackInProgress__c == target)
        continue;
      toUpdate.add(
        new Account(Id = a.Id, ChatterRollbackInProgress__c = target)
      );
    }
    if (toUpdate.isEmpty())
      return 0;
    List<Database.SaveResult> rs = Database.update(toUpdate, false);
    logSaveFailures(rs, 'ChatterRollbackInProgress__c=' + target);
    Integer ok = 0;
    for (Database.SaveResult r : rs) {
      if (r.isSuccess())
        ok++;
    }
    return ok;
  }

  // ------------------------------------------------------------------
  // start
  // ------------------------------------------------------------------

  public Database.QueryLocator start(Database.BatchableContext bc) {
    Set<String> k = this.keys;

    if (runMode == Mode.BY_SOURCE_AND_TARGET) {
      Id src = this.filterSourceAccountId;
      Id tgt = this.filterTargetAccountId;
      // tgt が null のログ（移行先未設定）も = :tgt で正しく一致する。
      return Database.getQueryLocator(
        [
          SELECT
            Id,
            FeedItemId__c,
            NewFeedItemId__c,
            RestoredFeedItemId__c,
            SourceAccount__c,
            TargetAccount__c,
            Step1Complete__c,
            Step2Complete__c,
            Step3Complete__c,
            RolledBack__c,
            RollbackError__c,
            RollbackAttemptCount__c
          FROM ChatterMigrationLog__c
          WHERE
            SourceAccount__c = :src
            AND TargetAccount__c = :tgt
            AND RolledBack__c = FALSE
          ORDER BY CreatedDate ASC
        ]
      );
    }

    if (runMode == Mode.BY_SOURCE_ACCOUNT) {
      Set<Id> accIds = new Set<Id>();
      for (String s : k) {
        Id parsed = toIdOrNull(s);
        if (parsed != null)
          accIds.add(parsed);
      }
      return Database.getQueryLocator(
        [
          SELECT
            Id,
            FeedItemId__c,
            NewFeedItemId__c,
            RestoredFeedItemId__c,
            SourceAccount__c,
            TargetAccount__c,
            Step1Complete__c,
            Step2Complete__c,
            Step3Complete__c,
            RolledBack__c,
            RollbackError__c,
            RollbackAttemptCount__c
          FROM ChatterMigrationLog__c
          WHERE SourceAccount__c IN :accIds AND RolledBack__c = FALSE
          ORDER BY CreatedDate ASC
        ]
      );
    }

    return Database.getQueryLocator(
      [
        SELECT
          Id,
          FeedItemId__c,
          NewFeedItemId__c,
          RestoredFeedItemId__c,
          SourceAccount__c,
          TargetAccount__c,
          Step1Complete__c,
          Step2Complete__c,
          Step3Complete__c,
          RolledBack__c,
          RollbackError__c,
          RollbackAttemptCount__c
        FROM ChatterMigrationLog__c
        WHERE FeedItemId__c IN :k AND RolledBack__c = FALSE
        ORDER BY CreatedDate ASC
      ]
    );
  }

  // ------------------------------------------------------------------
  // execute
  // ------------------------------------------------------------------

  public void execute(
    Database.BatchableContext bc,
    List<ChatterMigrationLog__c> scope
  ) {
    // 新FeedItemId → ログ
    Map<Id, ChatterMigrationLog__c> logByNewId = new Map<Id, ChatterMigrationLog__c>();
    // Step3完了かつ未復元 → 再作成が必要
    Set<Id> needRestore = new Set<Id>();
    // 削除候補（＝今回扱う全新FeedItem）
    Set<Id> allNewIds = new Set<Id>();
    // 新FeedItemId → 失敗理由
    Map<Id, String> errorByNewId = new Map<Id, String>();

    for (ChatterMigrationLog__c log : scope) {
      if (log.SourceAccount__c != null)
        touchedSourceAccountIds.add(log.SourceAccount__c);
      if (log.TargetAccount__c != null)
        touchedTargetAccountIds.add(log.TargetAccount__c);

      Id newId = toIdOrNull(log.NewFeedItemId__c);
      if (newId == null)
        continue; // 移行できていないログ → 戻すものが無い
      logByNewId.put(newId, log);
      allNewIds.add(newId);

      if (log.Step3Complete__c && String.isBlank(log.RestoredFeedItemId__c)) {
        needRestore.add(newId);
      }
    }

    if (allNewIds.isEmpty()) {
      updateLogs(scope, new Map<Id, Id>(), errorByNewId);
      return;
    }

    // ===== 1. 新側の内容を読み取る（削除より前に必ず実施）=====
    Map<Id, FeedItem> newFeedItems = new Map<Id, FeedItem>(
      [
        SELECT
          Id,
          ParentId,
          Body,
          Title,
          Type,
          LinkUrl,
          IsRichText,
          CreatedById,
          CreatedDate
        FROM FeedItem
        WHERE Id IN :allNewIds
      ]
    );

    List<FeedComment> newComments = new List<FeedComment>();
    if (!needRestore.isEmpty()) {
      newComments = [
        SELECT
          Id,
          FeedItemId,
          CommentBody,
          IsRichText,
          ThreadParentId,
          ThreadLevel,
          RelatedRecordId,
          CreatedById,
          CreatedDate
        FROM FeedComment
        WHERE FeedItemId IN :needRestore
        ORDER BY ThreadLevel ASC NULLS FIRST, CreatedDate ASC
      ];
    }

    Set<Id> newEntityIds = new Set<Id>();
    newEntityIds.addAll(needRestore);
    for (FeedComment c : newComments)
      newEntityIds.add(c.Id);

    List<FeedAttachment> newAttachments = new List<FeedAttachment>();
    if (!newEntityIds.isEmpty()) {
      newAttachments = [
        SELECT Id, FeedEntityId, RecordId, Title, Type, Value
        FROM FeedAttachment
        WHERE FeedEntityId IN :newEntityIds
      ];
    }

    // ===== 2. 移行元取引先に FeedItem を再作成 =====
    Map<Id, Id> newToRestoredFeedItemId = new Map<Id, Id>();

    if (!needRestore.isEmpty()) {
      List<FeedItem> toInsert = new List<FeedItem>();
      List<Id> ordered = new List<Id>();

      for (Id newId : needRestore) {
        FeedItem src = newFeedItems.get(newId);
        ChatterMigrationLog__c restoreLog = logByNewId.get(newId);

        if (src == null) {
          errorByNewId.put(
            newId,
            '新FeedItemが存在しないため復元できません（手動削除の可能性）'
          );
          continue;
        }
        if (restoreLog.SourceAccount__c == null) {
          errorByNewId.put(newId, '移行元取引先が未設定のため復元できません');
          continue;
        }

        FeedItem back = new FeedItem();
        back.ParentId = restoreLog.SourceAccount__c;
        back.Body = src.Body;
        back.Title = src.Title;
        back.Type = src.Type;
        back.LinkUrl = src.LinkUrl;
        back.IsRichText = src.IsRichText;
        back.CreatedById = src.CreatedById;
        back.CreatedDate = src.CreatedDate;

        toInsert.add(back);
        ordered.add(newId);
      }

      if (!toInsert.isEmpty()) {
        List<Database.SaveResult> rs = Database.insert(toInsert, false);
        for (Integer i = 0; i < rs.size(); i++) {
          if (rs[i].isSuccess()) {
            newToRestoredFeedItemId.put(ordered[i], rs[i].getId());
          } else {
            errorByNewId.put(
              ordered[i],
              'FeedItem再作成失敗: ' + rs[i].getErrors()[0].getMessage()
            );
          }
        }
      }
    }

    // ===== 3. コメントを復元（トップレベル → 返信 の2パス）=====
    Map<Id, Id> newToRestoredCommentId = new Map<Id, Id>();

    if (!newComments.isEmpty() && !newToRestoredFeedItemId.isEmpty()) {
      List<FeedComment> topLevel = new List<FeedComment>();
      List<FeedComment> replies = new List<FeedComment>();
      for (FeedComment c : newComments) {
        if (c.ThreadLevel == null || c.ThreadLevel == 0) {
          topLevel.add(c);
        } else {
          replies.add(c);
        }
      }
      restoreComments(
        topLevel,
        newToRestoredFeedItemId,
        newToRestoredCommentId,
        false
      );
      restoreComments(
        replies,
        newToRestoredFeedItemId,
        newToRestoredCommentId,
        true
      );
    }

    // ===== 4. 添付を復元 =====
    if (!newAttachments.isEmpty()) {
      Map<Id, Id> entityMap = new Map<Id, Id>();
      entityMap.putAll(newToRestoredFeedItemId);
      entityMap.putAll(newToRestoredCommentId);

      List<FeedAttachment> toInsert = new List<FeedAttachment>();
      List<Id> ordered = new List<Id>();
      for (FeedAttachment src : newAttachments) {
        Id restoredEntityId = entityMap.get(src.FeedEntityId);
        if (restoredEntityId == null)
          continue;

        FeedAttachment back = new FeedAttachment();
        back.FeedEntityId = restoredEntityId;
        back.RecordId = src.RecordId;
        back.Title = src.Title;
        back.Type = src.Type;
        back.Value = src.Value;
        toInsert.add(back);
        ordered.add(src.Id);
      }

      if (!toInsert.isEmpty()) {
        List<Database.SaveResult> rs = Database.insert(toInsert, false);
        for (Integer i = 0; i < rs.size(); i++) {
          if (!rs[i].isSuccess()) {
            System.debug(
              'FeedAttachment復元失敗: ' +
                rs[i].getErrors()[0].getMessage() +
                ' | NewAttachmentId=' +
                ordered[i]
            );
          }
        }
      }
    }

    // ===== 5. 行動（Event）の参照を移行元側に戻す =====
    revertEvents(allNewIds, logByNewId, newToRestoredFeedItemId, errorByNewId);

    // ===== 6. 新FeedItem を削除（配下のコメント・添付はカスケード削除）=====
    // 復元できていないものは削除しない（巻き戻しに失敗した状態で消すと復元不能になる）
    List<Id> deleteTargets = new List<Id>();
    for (Id newId : allNewIds) {
      if (!newFeedItems.containsKey(newId))
        continue; // 既に存在しない
      if (errorByNewId.containsKey(newId))
        continue; // 復元失敗 → 残す

      ChatterMigrationLog__c delLog = logByNewId.get(newId);
      if (delLog.Step3Complete__c) {
        Boolean restored =
          newToRestoredFeedItemId.containsKey(newId) ||
          String.isNotBlank(delLog.RestoredFeedItemId__c);
        if (!restored) {
          errorByNewId.put(
            newId,
            '復元FeedItemが作成できていないため新FeedItemを削除しませんでした'
          );
          continue;
        }
      }
      deleteTargets.add(newId);
    }

    if (!deleteTargets.isEmpty()) {
      List<FeedItem> dels = new List<FeedItem>();
      for (Id i : deleteTargets)
        dels.add(new FeedItem(Id = i));

      List<Database.DeleteResult> rs = Database.delete(dels, false);
      for (Integer i = 0; i < rs.size(); i++) {
        if (!rs[i].isSuccess()) {
          errorByNewId.put(
            deleteTargets[i],
            '新FeedItem削除失敗: ' + rs[i].getErrors()[0].getMessage()
          );
        }
      }
    }

    // ===== 7. ログ更新 =====
    updateLogs(scope, newToRestoredFeedItemId, errorByNewId);
  }

  // ------------------------------------------------------------------
  // finish
  // ------------------------------------------------------------------

  /**
   * 全ログがロールバック済みになった移行元取引先だけ、フラグと MergeCRM__c を戻す。
   *
   * 【R3(i) DMLの順序を反転した】
   *  1段目 MergeCRM__c = null           ← 先
   *  2段目 ChatterMigrated__c = false   ← 後
   *
   *  反転前は 1段目が成功して2段目が失敗すると
   *  「MergeCRM__c != null かつ ChatterMigrated__c = false」になり、
   *  これは Scheduler の候補条件そのものなので、巻き戻した直後に自動で再移行された。
   *  反転後は部分失敗しても MergeCRM__c が null になっているため候補に入らない。
   *
   *  反転前の順序だった理由は加算方式のカウンタ（Account_U_UpdateMigratedNumber）に
   *  由来する。R2 で再集計方式に変えてフローを非活性化したため、この理由は消えている。
   *  **したがってこの反転は R2 の先行リリースが前提である。**
   *
   * 【カウンタを明示的に再集計する理由】
   *  移行済み件数は加算方式では false に戻しても減算されない。R2 で新設した
   *  ChatterMigrationCounterRecalc に寄せて、実データから数え直す。
   *
   * 【フラグの解除】
   *  ChatterRollbackInProgress__c は成功・失敗・対象0件のいずれでも必ず false に戻す。
   *  戻し忘れると、その取引先が静かに移行対象外のまま残る。
   */
  public void finish(Database.BatchableContext bc) {
    System.debug(
      '=== ロールバック完了: 成功 ' +
        successCount +
        ' 件 / 失敗 ' +
        failureCount +
        ' 件 ==='
    );

    // R3(h): フラグの解除を最優先で行う。以降の後処理が落ちても解除は残す。
    Set<Id> flagTargets = new Set<Id>();
    flagTargets.addAll(touchedSourceAccountIds);
    flagTargets.addAll(touchedTargetAccountIds);
    try {
      Integer cleared = setRollbackInProgress(flagTargets, false);
      System.debug('ChatterRollbackInProgress__c を解除: ' + cleared + ' 件');
    } catch (Exception e) {
      System.debug(
        'ChatterRollbackInProgress__c の解除に失敗: ' + e.getMessage()
      );
    }

    // 後処理で例外が出ても、通知だけは必ず送る
    try {
      finishInternal();
    } catch (Exception e) {
      System.debug('ロールバックの後処理に失敗: ' + e.getMessage());
      rollbackErrors.record(
        'ロールバックの後処理に失敗: ' + e.getMessage(),
        null
      );
    }

    // R3(f): 失敗があれば R1 の通知に流す
    try {
      ChatterMigrationNotifier.notifyIfAny(PHASE, rollbackErrors);
    } catch (Exception e) {
      System.debug('ロールバック失敗の通知に失敗: ' + e.getMessage());
    }
  }

  /** finish の後処理本体（フラグ解除と通知の外側に切り出す）。 */
  private void finishInternal() {
    if (touchedSourceAccountIds.isEmpty()) {
      System.debug('対象取引先なし → 後処理をスキップ');
      return;
    }

    // 未ロールバックのログが残っている取引先は「途中」なのでフラグを触らない
    Set<Id> stillPending = new Set<Id>();
    for (ChatterMigrationLog__c log : [
      SELECT SourceAccount__c
      FROM ChatterMigrationLog__c
      WHERE
        SourceAccount__c IN :touchedSourceAccountIds
        AND RolledBack__c = FALSE
    ]) {
      if (log.SourceAccount__c != null)
        stillPending.add(log.SourceAccount__c);
    }

    Set<Id> completed = new Set<Id>();
    for (Id accId : touchedSourceAccountIds) {
      if (!stillPending.contains(accId))
        completed.add(accId);
    }

    if (completed.isEmpty()) {
      System.debug('全取引先で未ロールバックのログが残存 → フラグは変更しない');
      return;
    }

    // --- 1段目: マージ対象CRMコードをクリアして再移行を止める（R3(i) で先に実行）---
    // ここが先なので、2段目が失敗しても Scheduler の候補条件に入らない。
    List<Account> stage2 = new List<Account>();
    for (Id accId : completed) {
      stage2.add(new Account(Id = accId, MergeCRM__c = null));
    }
    logSaveFailures(Database.update(stage2, false), 'MergeCRM__c=null');

    // --- 2段目: 移行完了フラグを戻す ---
    List<Account> stage1 = new List<Account>();
    for (Id accId : completed) {
      stage1.add(new Account(Id = accId, ChatterMigrated__c = false));
    }
    logSaveFailures(Database.update(stage1, false), 'ChatterMigrated__c=false');

    // --- 3段目: プライマリ側の2カウンタを再集計（R2 の共通クラス）---
    recalcPrimaryCounters();
  }

  // ------------------------------------------------------------------
  // 内部処理
  // ------------------------------------------------------------------

  /**
   * コメントを復元する。
   * isReply=true のときは ThreadParentId を復元後のコメントIDに差し替える。
   */
  private void restoreComments(
    List<FeedComment> sources,
    Map<Id, Id> newToRestoredFeedItemId,
    Map<Id, Id> newToRestoredCommentId,
    Boolean isReply
  ) {
    if (sources.isEmpty())
      return;

    List<FeedComment> toInsert = new List<FeedComment>();
    List<Id> ordered = new List<Id>();

    for (FeedComment src : sources) {
      Id restoredFeedItemId = newToRestoredFeedItemId.get(src.FeedItemId);
      if (restoredFeedItemId == null)
        continue;

      FeedComment back = new FeedComment();
      back.FeedItemId = restoredFeedItemId;
      back.CommentBody = src.CommentBody;
      back.IsRichText = src.IsRichText;
      back.RelatedRecordId = src.RelatedRecordId;
      back.CreatedById = src.CreatedById;
      back.CreatedDate = src.CreatedDate;

      if (isReply) {
        Id restoredParent = newToRestoredCommentId.get(src.ThreadParentId);
        if (restoredParent != null)
          back.ThreadParentId = restoredParent;
      }

      toInsert.add(back);
      ordered.add(src.Id);
    }

    if (toInsert.isEmpty())
      return;

    List<Database.SaveResult> rs = Database.insert(toInsert, false);
    for (Integer i = 0; i < rs.size(); i++) {
      if (rs[i].isSuccess()) {
        newToRestoredCommentId.put(ordered[i], rs[i].getId());
      } else {
        System.debug(
          'FeedComment復元失敗: ' +
            rs[i].getErrors()[0].getMessage() +
            ' | NewCommentId=' +
            ordered[i]
        );
      }
    }
  }

  /**
   * 行動（Event）の ChatterId__c / WhatId / Destination__c を移行元側に戻す。
   * - Step3完了  : ChatterId__c = 復元FeedItemId
   * - Step3未完了: ChatterId__c = 旧FeedItemId（まだ残存している）
   * 復元できていない場合はEventを触らない（存在しないIDを指させない）。
   */
  private void revertEvents(
    Set<Id> allNewIds,
    Map<Id, ChatterMigrationLog__c> logByNewId,
    Map<Id, Id> newToRestoredFeedItemId,
    Map<Id, String> errorByNewId
  ) {
    Set<String> newIdStrings = new Set<String>();
    for (Id i : allNewIds)
      newIdStrings.add(String.valueOf(i));
    if (newIdStrings.isEmpty())
      return;

    List<Event> toUpdate = new List<Event>();
    // toUpdate と同じ添字で「その Event が指していた新FeedItemId」を持つ。
    // 更新に失敗したとき、どのログの失敗として扱うかを引くために必要。
    List<Id> newIdByRow = new List<Id>();

    // R3(d): アーカイブ済み活動も対象にする（ALL ROWS）。
    // 素の ALL ROWS はごみ箱の論理削除レコードも返し ENTITY_IS_DELETED で失敗するため、
    // AND IsDeleted = false を必ず併記する（本番のごみ箱に該当10件あり）。
    for (Event evt : [
      SELECT Id, ChatterId__c, WhatId, Destination__c
      FROM Event
      WHERE ChatterId__c IN :newIdStrings AND IsDeleted = FALSE
      ALL ROWS
    ]) {
      Id newId = toIdOrNull(evt.ChatterId__c);
      if (newId == null)
        continue;

      ChatterMigrationLog__c log = logByNewId.get(newId);
      if (log == null)
        continue;

      String revertTo;
      if (log.Step3Complete__c) {
        Id restored = newToRestoredFeedItemId.get(newId);
        if (restored == null)
          restored = toIdOrNull(log.RestoredFeedItemId__c);
        if (restored == null) {
          System.debug(
            '復元FeedItem未確定のためEventは変更しません: EventId=' + evt.Id
          );
          // 復元自体が失敗している場合は既に errorByNewId に入っているが、
          // 入っていない経路があっても新FeedItemを消させない。
          if (!errorByNewId.containsKey(newId)) {
            errorByNewId.put(
              newId,
              '復元FeedItemが未確定のためEventを差し戻せませんでした'
            );
          }
          continue;
        }
        revertTo = String.valueOf(restored);
      } else {
        if (String.isBlank(log.FeedItemId__c))
          continue;
        revertTo = log.FeedItemId__c;
      }

      evt.ChatterId__c = revertTo;
      if (log.SourceAccount__c != null) {
        evt.WhatId = log.SourceAccount__c;
        evt.Destination__c = log.SourceAccount__c;
      }
      toUpdate.add(evt);
      newIdByRow.add(newId);
    }

    if (toUpdate.isEmpty())
      return;

    List<Database.SaveResult> rs = Database.update(toUpdate, false);
    collectEventRevertFailures(rs, toUpdate, newIdByRow, errorByNewId);
  }

  /**
   * Event 差し戻しの失敗を errorByNewId に反映する（R3(g)・案A）。
   *
   * これを返さないと「復元は成功したが Event の差し戻しだけ失敗した」場合に
   * 新FeedItemが削除され、その Event が削除済みIdを指したまま残る。
   * **巻き戻し自身が宙に浮いたポインタを作る。**
   *
   * errorByNewId に入れることで
   *   ・新FeedItemは削除されない（既存の「復元失敗 → 残す」判定に乗る）
   *   ・RolledBack__c が立たず RollbackError__c に理由が残る
   *   ・次回実行の対象に自動的に入る（start が RolledBack__c = false で絞る）
   *
   * バッチからは失敗する Event 更新を作れないため、テストからは
   * 偽の Database.SaveResult を渡してこの分岐を検証する。
   */
  @TestVisible
  private void collectEventRevertFailures(
    List<Database.SaveResult> results,
    List<Event> updated,
    List<Id> newIdByRow,
    Map<Id, String> errorByNewId
  ) {
    if (results == null)
      return;

    for (Integer i = 0; i < results.size(); i++) {
      if (results[i].isSuccess())
        continue;

      String eventId = (i < updated.size() &&
        updated[i] != null)
        ? String.valueOf(updated[i].Id)
        : '(不明)';
      String reason = results[i].getErrors().isEmpty()
        ? '(理由不明)'
        : results[i].getErrors()[0].getMessage();

      String msg = 'Event差し戻し失敗: ' + reason + ' | EventId=' + eventId;
      System.debug(msg);

      if (i >= newIdByRow.size() || newIdByRow[i] == null)
        continue;
      if (!errorByNewId.containsKey(newIdByRow[i])) {
        errorByNewId.put(newIdByRow[i], msg);
      }
    }
  }

  /**
   * ログを更新する。
   * 失敗理由があるログは RolledBack__c を立てず、RollbackError__c に理由を残して
   * 次回の再実行対象にする。
   */
  private void updateLogs(
    List<ChatterMigrationLog__c> scope,
    Map<Id, Id> newToRestoredFeedItemId,
    Map<Id, String> errorByNewId
  ) {
    Datetime now = Datetime.now();

    for (ChatterMigrationLog__c log : scope) {
      Id newId = toIdOrNull(log.NewFeedItemId__c);

      if (newId != null && newToRestoredFeedItemId.containsKey(newId)) {
        log.RestoredFeedItemId__c = String.valueOf(
          newToRestoredFeedItemId.get(newId)
        );
      }

      // R3: 試行回数を必ず +1 する。成功しても加算する。
      // 「1回失敗」と「何度も失敗して詰まっている」を区別するための値なので、
      // 何回このログに手を出したかを素直に数える。
      Decimal attempts = (log.RollbackAttemptCount__c == null)
        ? 0
        : log.RollbackAttemptCount__c;
      log.RollbackAttemptCount__c = attempts + 1;

      String err = (newId == null) ? null : errorByNewId.get(newId);
      if (String.isNotBlank(err)) {
        log.RollbackError__c = err.abbreviate(255);
        failureCount++;
        // R3(f): R1 の通知に渡す。旧FeedItemId を添えるとメール本文で対象が分かる。
        rollbackErrors.record(err, log.SourceAccount__c, log.FeedItemId__c);
      } else {
        log.RolledBack__c = true;
        log.RolledBackDate__c = now;
        log.RollbackError__c = null;
        successCount++;
      }
    }

    logSaveFailures(
      Database.update(scope, false),
      'ChatterMigrationLog__c更新'
    );
  }

  /**
   * プライマリ取引先の2カウンタ（セカンダリ件数・移行済み件数）を再集計する。
   *
   * R3(e): 自前の再集計（旧 recalcMigratedCount）を撤去し、R2 で新設した
   * ChatterMigrationCounterRecalc に寄せた。同じ数え方の実装を2箇所に持たないため。
   *
   * 【移行元から逆引きしない理由】
   *  finish の時点で移行元の MergeCRM__c は null にしている。
   *  recalcBySourceAccountIds は移行元の MergeCRM__c からプライマリを逆引きするため、
   *  ここでは使えない。移行先（プライマリ）の CrmCode__c を直接引いて渡す。
   */
  private void recalcPrimaryCounters() {
    if (touchedTargetAccountIds.isEmpty()) {
      System.debug('移行先取引先が未確定 → 再集計をスキップ');
      return;
    }

    Set<String> primaryCrmCodes = new Set<String>();
    for (Account p : [
      SELECT Id, CrmCode__c
      FROM Account
      WHERE Id IN :touchedTargetAccountIds
    ]) {
      if (String.isNotBlank(p.CrmCode__c))
        primaryCrmCodes.add(p.CrmCode__c);
    }
    if (primaryCrmCodes.isEmpty()) {
      System.debug('プライマリのCRMコードが取得できず → 再集計をスキップ');
      return;
    }

    Integer updated = ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      primaryCrmCodes,
      rollbackErrors
    );
    System.debug('プライマリの再集計: ' + updated + ' 件更新');
  }

  /** SaveResult の失敗を debug に落とす共通処理 */
  private static void logSaveFailures(
    List<Database.SaveResult> results,
    String label
  ) {
    for (Database.SaveResult r : results) {
      if (!r.isSuccess()) {
        System.debug(
          label +
            ' 失敗: ' +
            r.getErrors()[0].getMessage() +
            ' | Id=' +
            r.getId()
        );
      }
    }
  }

  /** 不正な文字列で例外を投げずにIdへ変換する（変換できなければ null） */
  private static Id toIdOrNull(String value) {
    if (String.isBlank(value))
      return null;
    try {
      return (Id) value;
    } catch (Exception e) {
      return null;
    }
  }
}
