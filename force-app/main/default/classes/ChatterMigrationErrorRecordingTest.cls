/**
 * ChatterMigrationErrorRecordingTest
 *
 * A-1: 移行バッチの失敗理由が ChatterMigrationLog__c.MigrationError__c に記録されること。
 *
 * 【失敗の作り方】
 * Step2 は「新FeedItem に FeedComment を作り直す」処理なので、
 * ログが指す新FeedItem を事前に削除しておけばコメントの insert が確実に失敗する。
 *
 * 【アサートしないこと】
 * Limits.getEmailInvocations() は検証できない。
 * バッチの finish は非同期コンテキストで動くため、ガバナ制限のカウンタが
 * テストのコンテキストとは別に管理される。通知の検証は
 * ChatterMigrationNotifierTest で Notifier を直接呼んで行っている。
 *
 * 同様に static 変数（recipientsOverride）も非同期境界を越えないため、
 * バッチ経由のテストでは注入できない。
 */
@isTest
private class ChatterMigrationErrorRecordingTest {
  /**
   * Step2 でコメントの作成に失敗したとき、
   * 該当ログの MigrationError__c に理由が記録されること。
   */
  @isTest
  static void testStep2FailureIsRecordedOnLog() {
    // === プライマリ（双方向同意まで作る） ===
    Account primary = new Account(Name = 'ZZErrRecPrimary');
    insert primary;
    // CrmCode__c は自動採番のため insert 後に再クエリする
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;

    // === セカンダリ ===
    Account secondary = new Account(
      Name = 'ZZErrRecSecondary',
      MergeCRM__c = primary.CrmCode__c
    );
    insert secondary;

    // === 旧FeedItem＋コメント（移行対象） ===
    FeedItem oldFi = new FeedItem(
      ParentId = secondary.Id,
      Body = 'ZZ old body',
      Type = 'TextPost'
    );
    insert oldFi;
    insert new FeedComment(
      FeedItemId = oldFi.Id,
      CommentBody = 'ZZ old comment'
    );

    // === 新FeedItem（Step1が作ったつもりのもの） ===
    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = 'ZZ old body',
      Type = 'TextPost'
    );
    insert newFi;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );
    insert log;

    // === 意図的に失敗させる: 新FeedItem を削除しておく ===
    delete newFi;

    Test.startTest();
    Database.executeBatch(
      new ChatterMigrationStep2Batch(new Set<Id>{ secondary.Id }),
      50
    );
    Test.stopTest();

    ChatterMigrationLog__c after = [
      SELECT MigrationError__c, Step2Complete__c
      FROM ChatterMigrationLog__c
      WHERE Id = :log.Id
    ];

    System.assertNotEquals(
      null,
      after.MigrationError__c,
      '失敗理由が MigrationError__c に記録されること'
    );
    System.assert(
      after.MigrationError__c.startsWith('Step2'),
      'フェーズ名から始まること: ' + after.MigrationError__c
    );
    System.assertEquals(
      true,
      after.Step2Complete__c,
      'R1では既存挙動を変えないため、失敗があっても Step2Complete__c は true のまま'
    );
  }

  /**
   * 失敗がない正常系では MigrationError__c が空のままであること（無音の確認）。
   */
  @isTest
  static void testNoErrorRecordedOnSuccess() {
    Account primary = new Account(Name = 'ZZErrRecOkPrimary');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;

    Account secondary = new Account(
      Name = 'ZZErrRecOkSecondary',
      MergeCRM__c = primary.CrmCode__c
    );
    insert secondary;

    FeedItem oldFi = new FeedItem(
      ParentId = secondary.Id,
      Body = 'ZZ ok body',
      Type = 'TextPost'
    );
    insert oldFi;
    insert new FeedComment(
      FeedItemId = oldFi.Id,
      CommentBody = 'ZZ ok comment'
    );

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = 'ZZ ok body',
      Type = 'TextPost'
    );
    insert newFi;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    Database.executeBatch(
      new ChatterMigrationStep2Batch(new Set<Id>{ secondary.Id }),
      50
    );
    Test.stopTest();

    ChatterMigrationLog__c after = [
      SELECT MigrationError__c, Step2Complete__c
      FROM ChatterMigrationLog__c
      WHERE Id = :log.Id
    ];

    System.assertEquals(
      null,
      after.MigrationError__c,
      '正常時は MigrationError__c が空のままであること'
    );
    System.assertEquals(true, after.Step2Complete__c);
  }
}
