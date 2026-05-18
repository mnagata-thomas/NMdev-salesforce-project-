@isTest
private class ChatterMigrationStep1BatchTest {

    @TestSetup
    static void setup() {
        // プライマリ取引先A
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        // CrmCode__cは自動採番のため、挿入後に取得
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        // 非プライマリ取引先B
        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        // BにFeedItem作成
        List<FeedItem> feeds = new List<FeedItem>();
        for (Integer i = 0; i < 5; i++) {
            feeds.add(new FeedItem(
                ParentId = accB.Id,
                Body = 'Test post ' + i,
                Type = 'TextPost'
            ));
        }
        insert feeds;
    }

    @isTest
    static void testStep1Migration() {
        Account accA = [SELECT Id, CrmCode__c FROM Account WHERE Name = 'Primary A'];
        Account accB = [SELECT Id, CrmCode__c, MergeCRM__c FROM Account WHERE Name = 'NonPrimary B'];

        Set<Id> sourceIds = new Set<Id>{ accB.Id };

        Test.startTest();
        Database.executeBatch(new ChatterMigrationStep1Batch(sourceIds), 200);
        Test.stopTest();

        // ログが5件作成されていること
        List<ChatterMigrationLog__c> logs = [
            SELECT Id, FeedItemId__c, NewFeedItemId__c, Step1Complete__c
            FROM ChatterMigrationLog__c
            WHERE SourceAccount__c = :accB.Id
        ];
        System.assertEquals(5, logs.size(), 'ログが5件作成されるべき');

        for (ChatterMigrationLog__c log : logs) {
            System.assertEquals(true, log.Step1Complete__c, 'Step1完了フラグ');
            System.assertNotEquals(null, log.NewFeedItemId__c, '新FeedItemId');
        }

        // プライマリ取引先に新FeedItemが5件存在すること
        List<FeedItem> newFeeds = [
            SELECT Id FROM FeedItem
            WHERE ParentId = :accA.Id AND Type = 'TextPost'
        ];
        System.assertEquals(5, newFeeds.size(), 'プライマリに5件移行');
    }
}