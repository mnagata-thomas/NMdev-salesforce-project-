/**
 * ChatterMigrationRollbackController
 *
 * LWC `chatterMigrationRollback` の Apex コントローラ。
 * Chatter移行ログのレコードページから、そのログが属する（移行元・移行先）ペアの
 * 巻き戻しを要求する。
 *
 * 【役割は2つだけ】
 *  1. 実行前に確認すべき7項目を集めて返す（getPreCheck）
 *  2. 利用者が確認したら待機ジョブを登録する（requestRollback）
 *
 *  実処理は ChatterMigrationRollbackWaiter → ChatterMigrationRollbackBatch が行う。
 *  このクラスにはビジネスロジックを持たせない。
 *
 * 【共有モード: without sharing を選んだ理由】
 *  事前確認で見せる件数は「実際に復元される件数」と一致していなければならない。
 *  復元を行う ChatterMigrationRollbackBatch は system mode で動くため、
 *  画面の件数も同じ基準で数える必要がある。
 *  with sharing にすると、実行ユーザーの共有設定で見えない投稿が件数から落ち、
 *  **利用者が実際より小さい規模だと誤認して実行する**。
 *  代わりに、実行権限は下記の canRun 判定で明示的に絞る。
 *
 * 【実行権限の判定に権限セット名を直書きしない理由】
 *  プロファイル名・権限セット名の直書きは組織差で壊れる。
 *  巻き戻しに必要な権限そのもの——Account.ChatterRollbackInProgress__c を
 *  更新できるか——を Schema の describe で判定する。
 *  この項目の更新権限は ChatterMaigrationPermissionSet でのみ付与している。
 */
public without sharing class ChatterMigrationRollbackController {
  /**
   * 件数を数えるために Id を取得する上限。
   * この上限に達したら countsAreApproximate = true にして画面に概算と表示する。
   */
  @TestVisible
  private static final Integer FETCH_LIMIT = 10000;

  /**
   * テスト専用: 権限判定の差し替え。
   * テストクラスから「項目更新権限のないユーザー」を安定して作る手段がない
   * （プロファイル名の直書きが必要になり、組織差で壊れる）ため、
   * 権限なし分岐の検証はここを差し替えて行う。
   * **Test.isRunningTest() で守っているので本番の挙動には影響しない。**
   * ChatterMigrationRollbackWaiter.activeBatchOverrideForTest と同じ方式。
   */
  @TestVisible
  private static Boolean permissionOverrideForTest = null;

  /** 実行中と見なす移行・巻き戻しバッチ */
  private static final Set<String> ACTIVE_BATCH_NAMES = new Set<String>{
    'ChatterMigrationStep1Batch',
    'ChatterMigrationStep1_5Batch',
    'ChatterMigrationStep2Batch',
    'ChatterMigrationStep3Batch',
    'ChatterMigrationRollbackBatch'
  };

  /**
   * 実行前に画面へ返す内容（差分仕様書 5.3(7) の7項目）。
   * cacheable にしない理由: 「移行チェーンが稼働中か」「既に実行中か」は数秒で変わる。
   * クライアント側にキャッシュされると、古い状態を見て実行させてしまう。
   */
  public class PreCheck {
    // ① 移行元・移行先
    @AuraEnabled
    public Id sourceAccountId;
    @AuraEnabled
    public String sourceAccountName;
    @AuraEnabled
    public String sourceCrmCode;
    @AuraEnabled
    public Id targetAccountId;
    @AuraEnabled
    public String targetAccountName;
    @AuraEnabled
    public String targetCrmCode;

    // ② 対象ログ件数
    @AuraEnabled
    public Integer targetLogCount;

    // ③ 復元される件数
    @AuraEnabled
    public Integer feedItemCount;
    @AuraEnabled
    public Integer commentCount;
    @AuraEnabled
    public Integer attachmentCount;
    @AuraEnabled
    public Boolean countsAreApproximate;

    // ④ 参照が戻る Event 件数
    @AuraEnabled
    public Integer eventCount;

    // ⑤⑥⑦ と実行可否
    @AuraEnabled
    public Boolean canRun;
    @AuraEnabled
    public String blockReason;
    @AuraEnabled
    public Boolean chainRunning;
    @AuraEnabled
    public Boolean waiterPending;
    @AuraEnabled
    public Boolean alreadyInProgress;
    @AuraEnabled
    public List<String> warnings;
    @AuraEnabled
    public List<String> notices;

    public PreCheck() {
      this.targetLogCount = 0;
      this.feedItemCount = 0;
      this.commentCount = 0;
      this.attachmentCount = 0;
      this.eventCount = 0;
      this.countsAreApproximate = false;
      this.canRun = false;
      this.chainRunning = false;
      this.waiterPending = false;
      this.alreadyInProgress = false;
      this.warnings = new List<String>();
      this.notices = new List<String>();
    }
  }

  // ------------------------------------------------------------------
  // 事前確認
  // ------------------------------------------------------------------

  /**
   * ログ1件を起点に、実行前に確認すべき内容を返す。
   * 例外は AuraHandledException にして日本語の理由だけを返す（内部例外は見せない）。
   */
  @AuraEnabled
  public static PreCheck getPreCheck(Id logId) {
    try {
      return buildPreCheck(logId);
    } catch (Exception e) {
      System.debug(
        'getPreCheck 失敗: ' + e.getTypeName() + ' / ' + e.getMessage()
      );
      throw new AuraHandledException(
        '確認情報の取得に失敗しました。管理者に連絡してください。'
      );
    }
  }

  @TestVisible
  private static PreCheck buildPreCheck(Id logId) {
    PreCheck result = new PreCheck();

    if (logId == null) {
      result.blockReason = 'ログが指定されていません。';
      return result;
    }

    List<ChatterMigrationLog__c> anchors = [
      SELECT
        Id,
        SourceAccount__c,
        SourceAccount__r.Name,
        SourceAccount__r.CrmCode__c,
        SourceAccount__r.ChatterRollbackInProgress__c,
        TargetAccount__c,
        TargetAccount__r.Name,
        TargetAccount__r.CrmCode__c,
        TargetAccount__r.ChatterRollbackInProgress__c,
        RolledBack__c
      FROM ChatterMigrationLog__c
      WHERE Id = :logId
      LIMIT 1
    ];
    if (anchors.isEmpty()) {
      result.blockReason = '指定された移行ログが見つかりません。';
      return result;
    }
    ChatterMigrationLog__c anchor = anchors[0];

    result.sourceAccountId = anchor.SourceAccount__c;
    result.targetAccountId = anchor.TargetAccount__c;
    if (anchor.SourceAccount__c != null) {
      result.sourceAccountName = anchor.SourceAccount__r.Name;
      result.sourceCrmCode = anchor.SourceAccount__r.CrmCode__c;
    }
    if (anchor.TargetAccount__c != null) {
      result.targetAccountName = anchor.TargetAccount__r.Name;
      result.targetCrmCode = anchor.TargetAccount__r.CrmCode__c;
    }

    // ⑤ 移行元が存在しないなら、ここで実行を止める
    if (anchor.SourceAccount__c == null) {
      result.blockReason =
        '移行元取引先が設定されていないため復元できません。' +
        'マージ済みで取引先が削除された可能性があります。';
      return result;
    }

    // 実行権限（クラスの説明に理由を記載）
    if (!canUpdateRollbackFlag()) {
      result.blockReason =
        'ロールバックを実行する権限がありません。' +
        'Chatterの移行権限セットの割り当てが必要です。';
      return result;
    }

    // ② 対象ログ（このペアで未ロールバックのもの）
    Id src = anchor.SourceAccount__c;
    Id tgt = anchor.TargetAccount__c;
    List<ChatterMigrationLog__c> targets = [
      SELECT Id, NewFeedItemId__c, Step3Complete__c
      FROM ChatterMigrationLog__c
      WHERE
        SourceAccount__c = :src
        AND TargetAccount__c = :tgt
        AND RolledBack__c = FALSE
    ];
    result.targetLogCount = targets.size();

    if (targets.isEmpty()) {
      result.blockReason =
        'このペアに未ロールバックのログがありません。' +
        '既に巻き戻し済みの可能性があります。';
      return result;
    }

    // ③④ 復元される件数
    Set<Id> newFeedItemIds = new Set<Id>();
    Set<String> newFeedItemIdStrings = new Set<String>();
    for (ChatterMigrationLog__c log : targets) {
      if (String.isBlank(log.NewFeedItemId__c)) {
        continue;
      }
      try {
        newFeedItemIds.add((Id) log.NewFeedItemId__c);
        newFeedItemIdStrings.add(log.NewFeedItemId__c);
      } catch (Exception ignored) {
        // Id に変換できない値は集計対象から外す（移行できていないログ）
        System.debug('新FeedItemId が Id として不正: ' + log.NewFeedItemId__c);
      }
    }

    if (!newFeedItemIds.isEmpty()) {
      // 【COUNT() 集計 SOQL を使っていない理由】
      //  FeedItem / FeedComment / FeedAttachment は SOQL に制約のある標準オブジェクトで、
      //  集計クエリが使えるかどうかを組織で実測していない。使えなかった場合、
      //  画面が「確認情報の取得に失敗しました」しか出さなくなり、事前確認の意味が消える。
      //  対象は選択ペアのログ件数で上限が決まるため、Id を取って size() で数えても
      //  ヒープ・CPU の懸念はない。上限を超えた場合は概算であることを画面に出す。
      List<FeedItem> survivingFeedItems = [
        SELECT Id
        FROM FeedItem
        WHERE Id IN :newFeedItemIds
      ];
      result.feedItemCount = survivingFeedItems.size();

      // 添付は FeedItem 配下と FeedComment 配下の両方にある。
      // コメントの Id は添付の親としても使うので、1回の取得で兼用する。
      Set<Id> entityIds = new Set<Id>(newFeedItemIds);
      List<FeedComment> comments = [
        SELECT Id
        FROM FeedComment
        WHERE FeedItemId IN :newFeedItemIds
        LIMIT :FETCH_LIMIT
      ];
      for (FeedComment c : comments) {
        entityIds.add(c.Id);
      }
      result.commentCount = comments.size();
      if (comments.size() >= FETCH_LIMIT) {
        result.countsAreApproximate = true;
      }

      List<FeedAttachment> attachments = [
        SELECT Id
        FROM FeedAttachment
        WHERE FeedEntityId IN :entityIds
        LIMIT :FETCH_LIMIT
      ];
      result.attachmentCount = attachments.size();
      if (attachments.size() >= FETCH_LIMIT) {
        result.countsAreApproximate = true;
      }

      // ④ Event。抽出条件はバッチ側（revertEvents）と同じにする。
      // 素の ALL ROWS はごみ箱の論理削除レコードを拾うため IsDeleted = false を必ず付ける。
      // Event の COUNT() + ALL ROWS は SOQL リファレンスに用例がある組み合わせ。
      result.eventCount = [
        SELECT COUNT()
        FROM Event
        WHERE ChatterId__c IN :newFeedItemIdStrings AND IsDeleted = FALSE
        ALL ROWS
      ];
    }

    // ⑥ 移行チェーンの稼働状況。**稼働中でも実行を止めない。**
    result.chainRunning = countActiveBatches() > 0;
    result.waiterPending = ChatterMigrationRollbackWaiter.isPending();
    result.alreadyInProgress =
      anchor.SourceAccount__r.ChatterRollbackInProgress__c == true ||
      (anchor.TargetAccount__c != null &&
      anchor.TargetAccount__r.ChatterRollbackInProgress__c == true);

    if (result.waiterPending) {
      result.blockReason = '別のロールバックが待機中です。完了してから実行してください。';
      return result;
    }
    if (result.alreadyInProgress) {
      result.blockReason = 'この取引先は既にロールバック実行中です。完了を待ってください。';
      return result;
    }
    if (result.chainRunning) {
      result.notices.add(
        '移行チェーンが稼働中です。実行中の処理が終わるのを待ってから巻き戻しを開始します（最長60分）。'
      );
    }

    // ⑦ 同一移行元に別の移行先のログがあるか
    Integer otherPairLogs = [
      SELECT COUNT()
      FROM ChatterMigrationLog__c
      WHERE
        SourceAccount__c = :src
        AND TargetAccount__c != :tgt
        AND RolledBack__c = FALSE
    ];
    if (otherPairLogs > 0) {
      result.warnings.add(
        'この移行元には別の移行先のログが ' +
          otherPairLogs +
          ' 件あります。今回巻き戻すのは選択したペアの ' +
          result.targetLogCount +
          ' 件だけです。'
      );
      result.notices.add(
        '未ロールバックのログが残るため、移行元の「マージCRMコード」と「Chatter移行完了」は変更されません。'
      );
    }

    result.canRun = true;
    return result;
  }

  // ------------------------------------------------------------------
  // 実行要求
  // ------------------------------------------------------------------

  /**
   * 待機ジョブを登録する。実処理は Waiter → Batch が行う。
   *
   * **画面から呼ばれる直前にもう一度 buildPreCheck で検証する。**
   * 画面を開いてから実行するまでに状態が変わる（別のロールバックが始まる等）ため、
   * 表示時の判定を信用しない。
   *
   * @return 利用者に見せるメッセージ
   */
  @AuraEnabled
  public static String requestRollback(Id logId) {
    PreCheck check;
    try {
      check = buildPreCheck(logId);
    } catch (Exception e) {
      System.debug(
        'requestRollback の事前確認で失敗: ' +
          e.getTypeName() +
          ' / ' +
          e.getMessage()
      );
      throw new AuraHandledException(
        '実行前の確認に失敗しました。管理者に連絡してください。'
      );
    }

    if (!check.canRun) {
      throw new AuraHandledException(
        String.isBlank(check.blockReason)
          ? '実行できない状態です。画面を再読み込みして確認してください。'
          : check.blockReason
      );
    }

    try {
      Id cronId = ChatterMigrationRollbackWaiter.requestForLog(logId);
      System.debug('ロールバックを受付: logId=' + logId + ' cronId=' + cronId);
      return 'ロールバックを受け付けました。' +
        (check.chainRunning
          ? '実行中の移行処理が終わり次第、自動で開始します。'
          : '約1分後に開始します。') +
        '進捗は移行ログの「ロールバック済」「ロールバックエラー」で確認してください。';
    } catch (ChatterMigrationRollbackBatch.ChatterMigrationRollbackException e) {
      // 起動条件を満たさない場合。理由はそのまま見せてよい内容にしてある。
      throw new AuraHandledException(e.getMessage());
    } catch (Exception e) {
      System.debug(
        'requestRollback 失敗: ' + e.getTypeName() + ' / ' + e.getMessage()
      );
      throw new AuraHandledException(
        'ロールバックの受付に失敗しました。管理者に連絡してください。'
      );
    }
  }

  // ------------------------------------------------------------------
  // 内部処理
  // ------------------------------------------------------------------

  /**
   * 巻き戻しに必要な権限があるかを返す。
   *
   * 【なぜ項目の更新権限で判定するか】
   *  権限セット名・プロファイル名の直書きは組織差で壊れる。
   *  巻き戻しが実際に必要とする権限——Account.ChatterRollbackInProgress__c を
   *  更新できること——を describe で見る。この項目の編集権限は
   *  ChatterMaigrationPermissionSet でのみ付与している。
   */
  @TestVisible
  private static Boolean canUpdateRollbackFlag() {
    if (Test.isRunningTest() && permissionOverrideForTest != null) {
      return permissionOverrideForTest;
    }
    return Schema.SObjectType.Account.fields.ChatterRollbackInProgress__c.isUpdateable();
  }

  /** 実行中の移行・巻き戻しバッチの件数。Waiter と同じ条件にそろえている。 */
  private static Integer countActiveBatches() {
    return [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        JobType = 'BatchApex'
        AND Status IN ('Queued', 'Preparing', 'Processing', 'Holding')
        AND ApexClass.Name IN :ACTIVE_BATCH_NAMES
    ];
  }
}
