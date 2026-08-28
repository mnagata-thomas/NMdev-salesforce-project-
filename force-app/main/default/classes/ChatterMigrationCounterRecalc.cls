/**
 * ChatterMigrationCounterRecalc
 *
 * 【R2】マージ可否判定に使う2つのカウンタを「加算」ではなく
 * 「実データからの再集計」で更新する共通クラス。
 *
 * 改修前は Flow `Account_U_UpdateMigratedNumber` が
 * 「セカンダリの ChatterMigrated__c が true になったらプライマリの件数を +1」
 * していた。この加算方式には2つの穴があった。
 *
 *   ① 二重加算: ChatterMigrated__c が true → false → true になると +1 が2回走る。
 *      ロールバック（R3）はまさに false に戻すので、再移行のたびに増えていく。
 *   ② lost update（過少）: ChatterMigrationStep3Batch.finish は複数の取引先を
 *      1回の DML で更新する。同じプライマリを指すセカンダリが2件同時に true になると、
 *      両方のフロー実行が同じ値を読んで両方が base+1 を書くため、実際は +1 しか増えない。
 *
 * `MergeagbleFlag__c` は ChatterMigratedAccountNumber__c = SecondaryAccountNumber__c の
 * 等値判定なので、過少だと永久にマージできず、過大だと未移行のセカンダリが残っているのに
 * マージ可能になる。後者のほうが危険である。
 *
 * 【抽出条件】Flow `Account_U_UpdatePrimaryAccountNumber` と必ず一致させること。
 *   MergeCRM__c = <プライマリのCrmCode__c> かつ CrmCode__c != <プライマリのCrmCode__c>
 *
 * 【呼び出し元】
 *   ① ChatterMigrationStep3Batch.finish   … 移行完了と同時に整合させる
 *   ② ChatterMigrationRecalcBatch         … 毎日0:00に全件を整合させる
 *   ③ ChatterMigrationRollbackBatch（R3） … recalcMigratedCount() をここに置き換える
 */
public without sharing class ChatterMigrationCounterRecalc {
  /**
   * 移行の自動再試行の上限回数。
   * **ここが唯一の定義箇所**。ChatterMigrationScheduler の候補抽出SOQLもこの値を bind する。
   * 数式項目側には持たせない（2箇所に書くと必ずずれる）。
   */
  public static final Integer RETRY_LIMIT = 3;

  private static final String PHASE = '移行の自動再試行の停止';

  // === テスト用の観測点 ===
  @TestVisible
  private static Integer lastUpdatedCount = 0;
  @TestVisible
  private static Integer lastLimitReachedCount = 0;

  // ------------------------------------------------------------------
  // 再集計
  // ------------------------------------------------------------------

  /**
   * 移行元（セカンダリ）の Account Id から、その移行先プライマリを逆引きして再集計する。
   * ChatterMigrationStep3Batch.finish から使う。
   */
  public static Integer recalcBySourceAccountIds(Set<Id> sourceAccountIds) {
    if (sourceAccountIds == null || sourceAccountIds.isEmpty()) {
      return 0;
    }
    Set<String> primaryCrmCodes = new Set<String>();
    for (Account a : [
      SELECT Id, MergeCRM__c
      FROM Account
      WHERE Id IN :sourceAccountIds
    ]) {
      if (String.isNotBlank(a.MergeCRM__c)) {
        primaryCrmCodes.add(a.MergeCRM__c);
      }
    }
    return recalcByPrimaryCrmCodes(primaryCrmCodes, null);
  }

  /** 失敗を集計しない版（呼び出し側が失敗を通知しないとき）。 */
  public static Integer recalcByPrimaryCrmCodes(Set<String> primaryCrmCodes) {
    return recalcByPrimaryCrmCodes(primaryCrmCodes, null);
  }

  /**
   * プライマリの CrmCode__c 群を受け取り、2項目を実データから数え直して更新する。
   *
   * @param primaryCrmCodes プライマリの CrmCode__c の集合
   * @param errors          失敗を溜める Collector（null 可）
   * @return 更新に成功した件数
   */
  public static Integer recalcByPrimaryCrmCodes(
    Set<String> primaryCrmCodes,
    ChatterMigrationNotifier.Collector errors
  ) {
    lastUpdatedCount = 0;
    if (primaryCrmCodes == null || primaryCrmCodes.isEmpty()) {
      return 0;
    }

    // プライマリ本体を引く。存在しないコードは無視される。
    Map<String, Account> primaryByCode = new Map<String, Account>();
    for (Account p : [
      SELECT
        Id,
        Name,
        CrmCode__c,
        SecondaryAccountNumber__c,
        ChatterMigratedAccountNumber__c
      FROM Account
      WHERE CrmCode__c IN :primaryCrmCodes
    ]) {
      primaryByCode.put(p.CrmCode__c, p);
    }
    if (primaryByCode.isEmpty()) {
      return 0;
    }

    Map<String, Integer> secondaryCount = new Map<String, Integer>();
    Map<String, Integer> migratedCount = new Map<String, Integer>();
    for (String code : primaryByCode.keySet()) {
      secondaryCount.put(code, 0);
      migratedCount.put(code, 0);
    }

    // セカンダリを数える。プライマリ自身（自分指し）は数えない。
    for (Account s : [
      SELECT CrmCode__c, MergeCRM__c, ChatterMigrated__c
      FROM Account
      WHERE MergeCRM__c IN :primaryCrmCodes
    ]) {
      if (!secondaryCount.containsKey(s.MergeCRM__c)) {
        continue;
      }
      if (s.MergeCRM__c == s.CrmCode__c) {
        continue;
      }
      secondaryCount.put(s.MergeCRM__c, secondaryCount.get(s.MergeCRM__c) + 1);
      if (s.ChatterMigrated__c == true) {
        migratedCount.put(s.MergeCRM__c, migratedCount.get(s.MergeCRM__c) + 1);
      }
    }

    // 値が変わるものだけ更新する。不要な DML とフローの再発火を避ける。
    List<Account> toUpdate = new List<Account>();
    for (String code : primaryByCode.keySet()) {
      Account p = primaryByCode.get(code);
      Decimal newSecondary = secondaryCount.get(code);
      Decimal newMigrated = migratedCount.get(code);
      Boolean sameSecondary = (p.SecondaryAccountNumber__c == newSecondary);
      Boolean sameMigrated = (p.ChatterMigratedAccountNumber__c == newMigrated);
      if (sameSecondary && sameMigrated) {
        continue;
      }
      p.SecondaryAccountNumber__c = newSecondary;
      p.ChatterMigratedAccountNumber__c = newMigrated;
      toUpdate.add(p);
    }
    if (toUpdate.isEmpty()) {
      return 0;
    }

    Integer succeeded = 0;
    List<Database.SaveResult> results = Database.update(toUpdate, false);
    for (Integer i = 0; i < results.size(); i++) {
      if (results[i].isSuccess()) {
        succeeded++;
      } else if (errors != null) {
        errors.record(
          'カウンタ再集計の更新失敗: ' + results[i].getErrors()[0].getMessage(),
          toUpdate[i].Id
        );
      }
    }
    lastUpdatedCount = succeeded;
    System.debug(
      '=== カウンタ再集計: 対象 ' +
        toUpdate.size() +
        ' 件 / 成功 ' +
        succeeded +
        ' 件 ==='
    );
    return succeeded;
  }

  // ------------------------------------------------------------------
  // 移行の自動再試行の上限
  // ------------------------------------------------------------------

  /**
   * 移行完了フラグの更新に失敗した取引先の試行回数を +1 する。
   * 上限に達したものがあれば **1通だけ** 通知する。
   *
   * 上限に達した取引先は ChatterMigrationScheduler の候補抽出から外れるため、
   * この通知は「上限に達した瞬間」の1回だけ飛ぶ（次のサイクルでは候補にならない）。
   *
   * 【既知の限界】取引先そのものへの更新が一切通らない状態
   * （全項目更新を禁じる入力規則、レコードロック等）では試行回数も書けないため、
   * この歯止めは効かない。その場合は Scheduler を停止して原因を解消する運用対応になる。
   */
  public static void registerFailedAttempts(Set<Id> failedAccountIds) {
    lastLimitReachedCount = 0;
    if (failedAccountIds == null || failedAccountIds.isEmpty()) {
      return;
    }

    List<Account> targets = [
      SELECT Id, Name, ChatterMigrationAttemptCount__c
      FROM Account
      WHERE Id IN :failedAccountIds
    ];
    if (targets.isEmpty()) {
      return;
    }

    Set<Id> reachedLimit = new Set<Id>();
    for (Account a : targets) {
      Integer current = (a.ChatterMigrationAttemptCount__c == null)
        ? 0
        : a.ChatterMigrationAttemptCount__c.intValue();
      Integer next = current + 1;
      a.ChatterMigrationAttemptCount__c = next;
      if (next >= RETRY_LIMIT) {
        reachedLimit.add(a.Id);
      }
    }

    // ここでの更新失敗は debug のみに落とす。
    // 通知を増やすと「メールが飛び続けるのを止める」という目的に反する。
    for (Database.SaveResult sr : Database.update(targets, false)) {
      if (!sr.isSuccess()) {
        System.debug('試行回数の更新失敗: ' + sr.getErrors()[0].getMessage());
      }
    }

    lastLimitReachedCount = reachedLimit.size();
    if (reachedLimit.isEmpty()) {
      return;
    }
    ChatterMigrationNotifier.notifyIfAny(
      PHASE,
      reachedLimit.size(),
      buildLimitMessage(),
      reachedLimit
    );
  }

  @TestVisible
  private static String buildLimitMessage() {
    return '自動再試行が上限（' +
      RETRY_LIMIT +
      '回）に達したため、以降この取引先は移行の対象から外れます。' +
      '原因を解消したうえで「Chatter移行試行回数」を0に戻すか、「マージCRMコード」を再設定してください。';
  }
}
