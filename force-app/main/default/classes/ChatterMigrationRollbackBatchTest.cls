@isTest
private class ChatterMigrationRollbackBatchTest {

    @TestSetup
    static void setup() {
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        // 新FeedItem（移行済み想定）
        FeedItem newFi = new FeedItem(ParentId = accA.Id, Body = 'Migrated post', Type = 'TextPost');
        insert newFi;

        // Step3完了済みログ（旧FeedItemは既に削除済み想定）
        insert new ChatterMigrationLog__c(
            FeedItemId__c    = 'fakeOldFeedItemId01',
            NewFeedItemId__c = newFi.Id,
            SourceAccount__c = accB.Id,
            TargetAccount__c = accA.Id,
            Step1Complete__c = true,
            Step2Complete__c = true,
            Step3Complete__c = true,
            RolledBack__c    = false
        );
    }

    @isTest
    static void testRollback() {
        ChatterMigrationLog__c log = [
            SELECT FeedItemId__c, NewFeedItemId__c
            FROM ChatterMigrationLog__c LIMIT 1
        ];

        Set<String> ids = new Set<String>{ log.FeedItemId__c };

        Test.startTest();
        Database.executeBatch(new ChatterMigrationRollbackBatch(ids), 200);
        Test.stopTest();

        // ログがロールバック済みになっていること
        ChatterMigrationLog__c updatedLog = [
            SELECT RolledBack__c FROM ChatterMigrationLog__c LIMIT 1
        ];
        System.assertEquals(true, updatedLog.RolledBack__c, 'ロールバック済み');

        // 新FeedItemが削除されていること
        List<FeedItem> remainingFeeds = [
            SELECT Id FROM FeedItem WHERE Id = :log.NewFeedItemId__c
        ];
        System.assertEquals(0, remainingFeeds.size(), '新FeedItem削除済み');
    }
}