/**
 * ChatterMigrationStep1_5BatchTest
 *
 * Step1.5: Event 付け替え処理のテスト。
 * - ChatterId__c: 旧FeedItemId → 新FeedItemId
 * - WhatId: 元ソースAccount → プライマリAccount
 * - Destination__c: 同上
 */
@isTest
private class ChatterMigrationStep1_5BatchTest {
  @TestSetup
  static void setup() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    // 旧FeedItem（NonPrimary側）
    FeedItem oldFi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Old post',
      Type = 'TextPost'
    );
    insert oldFi;

    // 新FeedItem（Primary側）
    FeedItem newFi = new FeedItem(
      ParentId = accA.Id,
      Body = 'Old post',
      Type = 'TextPost'
    );
    insert newFi;

    // Step1完了済みLog
    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );

    // 旧FeedItemを参照するEvent
    //
    // FeedType__c は必須かつ制限付き選択リストで、既定値が
    // CASE($User.DepartmentList__c, ...) のため部署未設定ユーザーでは空になる。
    // 空だと依存選択リスト BreedType__c の既定値「未分類」が
    // INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST で落ちるため必ず明示する。
    //
    // ActivityReportFlag__c = false は Opportunity_C_NextEvent2 の
    // 入口条件（ActivityReportFlag__c = true）を外してフローを起動させないため。
    Event evt = new Event(
      Subject = 'TEST Event',
      ChatterId__c = oldFi.Id,
      WhatId = accB.Id, // 元はソースAccountに紐づいている
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );
    insert evt;
  }

  /**
   * Step1.5 が Event.ChatterId__c / WhatId を新Account側に付け替えること。
   */
  @isTest
  static void testEventLinkageUpdate() {
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];
    Account accA = [SELECT Id FROM Account WHERE Name = 'Primary A'];

    ChatterMigrationLog__c log = [
      SELECT FeedItemId__c, NewFeedItemId__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
      LIMIT 1
    ];

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep1_5Batch(sourceIds), 200);
    Test.stopTest();

    // === 検証 ===
    Event after = [
      SELECT ChatterId__c, WhatId
      FROM Event
      WHERE Subject = 'TEST Event'
      LIMIT 1
    ];
    System.assertEquals(
      log.NewFeedItemId__c,
      after.ChatterId__c,
      'ChatterId__c が新FeedItemId に付け替わるべき'
    );
    System.assertEquals(
      accA.Id,
      after.WhatId,
      'WhatId がプライマリAccountに付け替わるべき'
    );
  }

  /**
   * 旧Idと一致しないEventは更新されないこと（冪等性確認）。
   */
  @isTest
  static void testUnrelatedEventNotAffected() {
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];

    // 旧FeedItemとは無関係なEvent
    Event evt = new Event(
      Subject = 'TEST Unrelated',
      ChatterId__c = '0D5000000000000', // 偽のIdっぽい文字列
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );
    insert evt;

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep1_5Batch(sourceIds), 200);
    Test.stopTest();

    Event after = [
      SELECT ChatterId__c
      FROM Event
      WHERE Subject = 'TEST Unrelated'
      LIMIT 1
    ];
    System.assertEquals(
      '0D5000000000000',
      after.ChatterId__c,
      '関係ないEventは触られないべき'
    );
  }
}
