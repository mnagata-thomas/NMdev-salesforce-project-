/**
 * ChatterMigrationCounterRecalcTest
 *
 * 【R2】カウンタ再集計と、移行の自動再試行の上限のテスト。
 * CrmCode__c は自動採番なので、挿入後に必ず再取得する。
 * Account.Name は Account_CU_ChangeName で全角化されるため、Name での突合は避ける。
 */
@isTest
private class ChatterMigrationCounterRecalcTest {
  /** プライマリ1件＋セカンダリ3件（うち2件が移行済み）を作る。 */
  private static Account buildFamily() {
    Account primary = new Account(Name = 'RecalcPrimary');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];

    // プライマリは自分指し（マージ先として確定）
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;

    insert new List<Account>{
      new Account(
        Name = 'RecalcSecondary1',
        MergeCRM__c = primary.CrmCode__c,
        ChatterMigrated__c = true
      ),
      new Account(
        Name = 'RecalcSecondary2',
        MergeCRM__c = primary.CrmCode__c,
        ChatterMigrated__c = true
      ),
      new Account(
        Name = 'RecalcSecondary3',
        MergeCRM__c = primary.CrmCode__c,
        ChatterMigrated__c = false
      )
    };
    return primary;
  }

  private static Account reload(Id accountId) {
    return [
      SELECT
        Id,
        CrmCode__c,
        SecondaryAccountNumber__c,
        ChatterMigratedAccountNumber__c,
        MergeagbleFlag__c,
        ChatterMigrationAttemptCount__c
      FROM Account
      WHERE Id = :accountId
    ];
  }

  // ------------------------------------------------------------------
  // 再集計
  // ------------------------------------------------------------------

  @isTest
  static void testRecalcCountsSecondariesAndMigrated() {
    Account primary = buildFamily();

    Test.startTest();
    Integer updated = ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c }
    );
    Test.stopTest();

    System.assertEquals(1, updated, 'プライマリ1件が更新される');
    Account after = reload(primary.Id);
    System.assertEquals(3, after.SecondaryAccountNumber__c, 'セカンダリは3件');
    System.assertEquals(
      2,
      after.ChatterMigratedAccountNumber__c,
      'うち移行済みは2件'
    );
    System.assertEquals(
      false,
      after.MergeagbleFlag__c,
      '3件中2件なのでまだマージ不可'
    );
  }

  @isTest
  static void testRecalcExcludesPrimaryItself() {
    // セカンダリ0件のプライマリ。自分指しの自分自身を数えてしまうと1件になる。
    Account primary = new Account(Name = 'LonelyPrimary');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;

    Test.startTest();
    ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c }
    );
    Test.stopTest();

    Account after = reload(primary.Id);
    System.assertEquals(
      0,
      after.SecondaryAccountNumber__c,
      'プライマリ自身は数えない'
    );
    System.assertEquals(
      0,
      after.ChatterMigratedAccountNumber__c,
      'プライマリ自身は数えない'
    );
  }

  @isTest
  static void testAllMigratedMakesMergeable() {
    Account primary = new Account(Name = 'AllDonePrimary');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;
    insert new Account(
      Name = 'AllDoneSecondary',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true
    );

    Test.startTest();
    ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c }
    );
    Test.stopTest();

    Account after = reload(primary.Id);
    System.assertEquals(1, after.SecondaryAccountNumber__c);
    System.assertEquals(1, after.ChatterMigratedAccountNumber__c);
    System.assertEquals(
      true,
      after.MergeagbleFlag__c,
      '全件移行済みならマージ可能になる'
    );
  }

  @isTest
  static void testRecalcBySourceAccountIds() {
    Account primary = buildFamily();
    Account secondary = [
      SELECT Id
      FROM Account
      WHERE MergeCRM__c = :primary.CrmCode__c AND ChatterMigrated__c = TRUE
      LIMIT 1
    ];

    Test.startTest();
    Integer updated = ChatterMigrationCounterRecalc.recalcBySourceAccountIds(
      new Set<Id>{ secondary.Id }
    );
    Test.stopTest();

    System.assertEquals(
      1,
      updated,
      'セカンダリのIdからプライマリを逆引きして更新できる'
    );
    System.assertEquals(3, reload(primary.Id).SecondaryAccountNumber__c);
  }

  @isTest
  static void testRecalcSkipsWhenAlreadyCorrect() {
    Account primary = buildFamily();
    ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c }
    );

    Test.startTest();
    Integer secondRun = ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c }
    );
    Test.stopTest();

    System.assertEquals(0, secondRun, '値が変わらないなら DML しない（冪等）');
  }

  @isTest
  static void testRecalcHandlesNullEmptyAndUnknown() {
    Test.startTest();
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(null),
      'null'
    );
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(new Set<String>()),
      '空'
    );
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
        new Set<String>{ 'NO-SUCH-CODE' }
      ),
      '存在しないコード'
    );
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.recalcBySourceAccountIds(null),
      'null'
    );
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.recalcBySourceAccountIds(new Set<Id>()),
      '空'
    );
    Test.stopTest();
  }

  @isTest
  static void testRecalcCollectsErrorsWhenCollectorGiven() {
    Account primary = buildFamily();
    ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

    Test.startTest();
    Integer updated = ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      new Set<String>{ primary.CrmCode__c },
      errors
    );
    Test.stopTest();

    System.assertEquals(1, updated, '成功しているので更新1件');
    System.assertEquals(
      false,
      errors.hasFailure(),
      '成功時は Collector に何も溜まらない'
    );
  }

  // ------------------------------------------------------------------
  // 自動再試行の上限
  // ------------------------------------------------------------------

  @isTest
  static void testRegisterFailedAttemptsIncrementsFromNull() {
    Account acc = new Account(Name = 'AttemptTarget');
    insert acc;

    Test.startTest();
    ChatterMigrationCounterRecalc.registerFailedAttempts(new Set<Id>{ acc.Id });
    Test.stopTest();

    System.assertEquals(
      1,
      reload(acc.Id).ChatterMigrationAttemptCount__c,
      'null からは1になる'
    );
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.lastLimitReachedCount,
      'まだ上限ではない'
    );
  }

  @isTest
  static void testRegisterFailedAttemptsReachesLimitAndNotifies() {
    Account acc = new Account(
      Name = 'AttemptLimitTarget',
      ChatterMigrationAttemptCount__c = ChatterMigrationCounterRecalc.RETRY_LIMIT -
        1
    );
    insert acc;

    Test.startTest();
    ChatterMigrationCounterRecalc.registerFailedAttempts(new Set<Id>{ acc.Id });
    Test.stopTest();

    System.assertEquals(
      ChatterMigrationCounterRecalc.RETRY_LIMIT,
      reload(acc.Id).ChatterMigrationAttemptCount__c,
      '上限値まで加算される'
    );
    System.assertEquals(
      1,
      ChatterMigrationCounterRecalc.lastLimitReachedCount,
      '上限到達を1件検知する'
    );

    // 通知が「どちらの経路で」出たかは環境依存にしない。
    // ApexEmailNotification は設定オブジェクトなのでテストコンテキストからも見える。
    // 宛先が登録されている組織ではメール経路、0件の組織では ErrorRaiser 経路になる。
    Boolean notified =
      ChatterMigrationNotifier.lastEmailSent ||
      ChatterMigrationNotifier.lastRaiserEnqueued;
    System.assertEquals(true, notified, '通知経路のいずれかが動く');
    System.assertNotEquals(
      null,
      ChatterMigrationNotifier.lastBody,
      '本文が組み立てられる'
    );
    System.assertEquals(
      true,
      ChatterMigrationNotifier.lastBody.contains('自動再試行が上限'),
      '本文に上限到達の理由が入る'
    );
  }

  @isTest
  static void testRegisterFailedAttemptsHandlesNullEmptyAndMissing() {
    Test.startTest();
    ChatterMigrationCounterRecalc.registerFailedAttempts(null);
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.lastLimitReachedCount,
      'null'
    );
    ChatterMigrationCounterRecalc.registerFailedAttempts(new Set<Id>());
    System.assertEquals(
      0,
      ChatterMigrationCounterRecalc.lastLimitReachedCount,
      '空'
    );
    Test.stopTest();
  }

  @isTest
  static void testLimitMessageMentionsLimitAndRecovery() {
    String message = ChatterMigrationCounterRecalc.buildLimitMessage();
    System.assertEquals(
      true,
      message.contains(
        String.valueOf(ChatterMigrationCounterRecalc.RETRY_LIMIT)
      ),
      '上限回数が本文に入る'
    );
    System.assertEquals(
      true,
      message.contains('Chatter移行試行回数'),
      '復帰手段が本文に入る'
    );
    System.assertEquals(
      true,
      message.contains('マージCRMコード'),
      '復帰手段が本文に入る'
    );
  }
}
