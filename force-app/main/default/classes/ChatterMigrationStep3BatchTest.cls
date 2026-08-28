@isTest
private class ChatterMigrationStep3BatchTest {
  @TestSetup
  static void setup() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // プライマリAは自分自身を指す MergeCRM__c をセット (= マージ先確定)
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    // 旧FeedItem
    FeedItem oldFi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Old post',
      Type = 'TextPost'
    );
    insert oldFi;

    // 新FeedItem
    FeedItem newFi = new FeedItem(
      ParentId = accA.Id,
      Body = 'Old post',
      Type = 'TextPost'
    );
    insert newFi;

    // Step2完了済みログ
    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = false,
      RolledBack__c = false
    );
  }

  @isTest
  static void testStep3Migration() {
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];
    ChatterMigrationLog__c log = [
      SELECT FeedItemId__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
      LIMIT 1
    ];

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep3Batch(sourceIds), 200);
    Test.stopTest();

    // 旧FeedItemが削除されていること
    List<FeedItem> oldFeeds = [
      SELECT Id
      FROM FeedItem
      WHERE Id = :log.FeedItemId__c
    ];
    System.assertEquals(0, oldFeeds.size(), '旧FeedItem削除済み');

    // Step3完了フラグ
    ChatterMigrationLog__c updatedLog = [
      SELECT Step3Complete__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
      LIMIT 1
    ];
    System.assertEquals(true, updatedLog.Step3Complete__c, 'Step3完了');

    // ChatterMigrated__c = true
    Account updatedAcc = [
      SELECT ChatterMigrated__c
      FROM Account
      WHERE Id = :accB.Id
    ];
    System.assertEquals(true, updatedAcc.ChatterMigrated__c, '移行完了フラグ');

    // R2: 移行完了と同時にプライマリの2カウンタが再集計されていること
    Account primary = [
      SELECT
        SecondaryAccountNumber__c,
        ChatterMigratedAccountNumber__c,
        MergeagbleFlag__c
      FROM Account
      WHERE Name LIKE '%Primary%' AND MergeCRM__c != NULL
      LIMIT 1
    ];
    System.assertEquals(
      1,
      primary.SecondaryAccountNumber__c,
      'R2: セカンダリ1件'
    );
    System.assertEquals(
      1,
      primary.ChatterMigratedAccountNumber__c,
      'R2: 移行済み1件'
    );
    System.assertEquals(
      true,
      primary.MergeagbleFlag__c,
      'R2: 全件移行済みなのでマージ可能'
    );
  }

  /**
   * R2: 移行完了フラグの更新が失敗したときに、試行回数の加算対象へ入ることを確認する。
   *
   * バッチ経由では DML 失敗を意図的に起こせないため、
   * 偽の Database.SaveResult を JSON.deserialize で作り、
   * 切り出した collectAccountFailures に直接渡して分岐を通す。
   */
  @isTest
  static void testCollectAccountFailuresPicksUpFailedAccounts() {
    Account accB = [
      SELECT Id
      FROM Account
      WHERE Name LIKE '%NonPrimary%'
      LIMIT 1
    ];

    Database.SaveResult failed = (Database.SaveResult) JSON.deserialize(
      '{"success":false,"errors":[{"message":"テスト用の強制失敗","statusCode":"FIELD_CUSTOM_VALIDATION_EXCEPTION","fields":[]}]}',
      Database.SaveResult.class
    );
    Database.SaveResult ok = (Database.SaveResult) JSON.deserialize(
      '{"success":true,"errors":[]}',
      Database.SaveResult.class
    );

    ChatterMigrationStep3Batch batch = new ChatterMigrationStep3Batch(
      new Set<Id>{ accB.Id }
    );
    Set<Id> flagFailed = new Set<Id>();

    Test.startTest();
    batch.collectAccountFailures(
      new List<Database.SaveResult>{ failed, ok },
      new List<Account>{ accB, accB },
      flagFailed
    );
    Test.stopTest();

    System.assertEquals(
      1,
      flagFailed.size(),
      '失敗した1件だけが加算対象になる'
    );
    System.assertEquals(
      true,
      flagFailed.contains(accB.Id),
      '失敗した取引先のId'
    );
  }
}
