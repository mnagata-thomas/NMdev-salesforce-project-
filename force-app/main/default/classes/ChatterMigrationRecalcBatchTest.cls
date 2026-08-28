/**
 * ChatterMigrationRecalcBatchTest
 *
 * 【R2】日次のカウンタ再集計バッチのテスト。
 * 「フローの発火に依存せず実データから数え直す」ことを、
 * わざとずらした値の状態から確認する。
 *
 * 【注意】プライマリの MergeCRM__c を更新すると Flow
 * Account_U_UpdatePrimaryAccountNumber（R2で ForPrimaryAccount に接続を追加した）が発火し、
 * SecondaryAccountNumber__c を数え直して上書きする。
 * したがって「ずらす更新」は MergeCRM__c を変えない別の DML で行う必要がある。
 */
@isTest
private class ChatterMigrationRecalcBatchTest {
  /** カウンタがずれているプライマリと、その配下のセカンダリ2件（1件だけ移行済み）を作る。 */
  private static Account buildDriftedFamily() {
    Account primary = new Account(Name = 'DriftPrimary');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];

    // ① マージ先として確定（ここでフローが発火する）
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;

    // ② セカンダリを作る（作成ではフローは発火しない = 既存の穴）
    insert new List<Account>{
      new Account(
        Name = 'DriftSecondary1',
        MergeCRM__c = primary.CrmCode__c,
        ChatterMigrated__c = true
      ),
      new Account(
        Name = 'DriftSecondary2',
        MergeCRM__c = primary.CrmCode__c,
        ChatterMigrated__c = false
      )
    };

    // ③ わざとずらす。MergeCRM__c を変えないのでフローは発火せず、値が残る。
    //    加算方式の二重加算で「9 vs 9」になっていた状態の再現。
    update new Account(
      Id = primary.Id,
      SecondaryAccountNumber__c = 9,
      ChatterMigratedAccountNumber__c = 9
    );
    return primary;
  }

  private static Account reload(Id accountId) {
    return [
      SELECT
        SecondaryAccountNumber__c,
        ChatterMigratedAccountNumber__c,
        MergeagbleFlag__c
      FROM Account
      WHERE Id = :accountId
    ];
  }

  @isTest
  static void testDriftedEqualCountersAreWronglyMergeable() {
    // 是正前は「9 vs 9」で MergeagbleFlag__c が true になってしまうことを先に固定する。
    // これが加算方式の一番危険な症状（未移行のセカンダリが残っているのにマージ可能に見える）。
    Account primary = buildDriftedFamily();
    System.assertEquals(
      true,
      reload(primary.Id).MergeagbleFlag__c,
      '是正前は未移行が残っているのにマージ可能になってしまう'
    );
  }

  @isTest
  static void testBatchFixesDriftedCounters() {
    Account primary = buildDriftedFamily();

    Test.startTest();
    Database.executeBatch(
      new ChatterMigrationRecalcBatch(),
      ChatterMigrationRecalcBatch.SCOPE_SIZE
    );
    Test.stopTest();

    Account after = reload(primary.Id);
    System.assertEquals(
      2,
      after.SecondaryAccountNumber__c,
      'セカンダリ2件に是正される'
    );
    System.assertEquals(
      1,
      after.ChatterMigratedAccountNumber__c,
      '移行済み1件に是正される'
    );
    System.assertEquals(
      false,
      after.MergeagbleFlag__c,
      '誤ってマージ可能だった状態が解消される'
    );
  }

  @isTest
  static void testSchedulableEntryPointRunsBatch() {
    Account primary = buildDriftedFamily();

    Test.startTest();
    new ChatterMigrationRecalcBatch().execute((SchedulableContext) null);
    Test.stopTest();

    System.assertEquals(
      2,
      reload(primary.Id).SecondaryAccountNumber__c,
      'Schedulable の入口からバッチが起動する'
    );
  }

  @isTest
  static void testScheduleDailyRegistersCronTrigger() {
    // Test.startTest/stopTest で囲まない。
    // 囲むと stopTest でスケジュールジョブが発火し、その中から Database.executeBatch が
    // 呼ばれる入れ子の非同期になるため。ここで確認したいのは登録内容だけである。
    //
    // 【重要】System.schedule はテストコンテキストからも**組織の実ジョブと同名で衝突する。**
    // 日次バッチを組織に登録済みの環境で無条件に scheduleDaily() を呼ぶと
    // AsyncException（すでに実行がスケジュールされています）で落ちる。
    // このテストの目的は「登録内容が正しいこと」なので、
    // 既に登録済みならそれを検証対象にする（2026-08-28 に実際に落ちて判明）。
    List<CronTrigger> existing = [
      SELECT Id
      FROM CronTrigger
      WHERE CronJobDetail.Name = :ChatterMigrationRecalcBatch.JOB_NAME
    ];
    Id jobId = existing.isEmpty()
      ? (Id) ChatterMigrationRecalcBatch.scheduleDaily()
      : existing[0].Id;

    System.assertNotEquals(null, jobId, 'スケジュールジョブが存在する');
    List<CronTrigger> triggers = [
      SELECT Id, CronExpression, CronJobDetail.Name
      FROM CronTrigger
      WHERE Id = :jobId
    ];
    System.assertEquals(1, triggers.size(), 'CronTrigger が1件存在する');
    System.assertEquals(
      ChatterMigrationRecalcBatch.CRON_EXP,
      triggers[0].CronExpression,
      '毎日0:00'
    );
    System.assertEquals(
      ChatterMigrationRecalcBatch.JOB_NAME,
      triggers[0].CronJobDetail.Name,
      'ジョブ名'
    );
  }

  @isTest
  static void testBatchIgnoresAccountsWithoutMergeCrm() {
    // MergeCRM__c が空の取引先は start の対象外なので、カウンタが触られない
    Account other = new Account(
      Name = 'NoMergeCrm',
      SecondaryAccountNumber__c = 7
    );
    insert other;

    Test.startTest();
    Database.executeBatch(
      new ChatterMigrationRecalcBatch(),
      ChatterMigrationRecalcBatch.SCOPE_SIZE
    );
    Test.stopTest();

    System.assertEquals(
      7,
      reload(other.Id).SecondaryAccountNumber__c,
      'マージCRMコードが無い取引先は対象外'
    );
  }
}
