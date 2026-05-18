@isTest
private class ChatterMigrationStep3BatchTest {

    @TestSetup
    static void setup() {
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        // 旧FeedItem
        FeedItem oldFi = new FeedItem(ParentId = accB.Id, Body = 'Old post', Type = 'TextPost');
        insert oldFi;

        // 新FeedItem
        FeedItem newFi = new FeedItem(ParentId = accA.Id, Body = 'Old post', Type = 'TextPost');
        insert newFi;

        // Step2完了済みログ
        insert new ChatterMigrationLog__c(
            FeedItemId__c    = oldFi.Id,
            NewFeedItemId__c = newFi.Id,
            SourceAccount__c = accB.Id,
            TargetAccount__c = accA.Id,
            Step1Complete__c = true,
            Step2Complete__c = true,
            Step3Complete__c = false,
            RolledBack__c    = false
        );
    }

    @isTest
    static void testStep3Migration() {
        Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];
        ChatterMigrationLog__c log = [
            SELECT FeedItemId__c FROM ChatterMigrationLog__c
            WHERE SourceAccount__c = :accB.Id LIMIT 1
        ];

        Set<Id> sourceIds = new Set<Id>{ accB.Id };

        Test.startTest();
        Database.executeBatch(new ChatterMigrationStep3Batch(sourceIds), 200);
        Test.stopTest();

        // 旧FeedItemが削除されていること
        List<FeedItem> oldFeeds = [
            SELECT Id FROM FeedItem WHERE Id = :log.FeedItemId__c
        ];
        System.assertEquals(0, oldFeeds.size(), '旧FeedItem削除済み');

        // Step3完了フラグ
        ChatterMigrationLog__c updatedLog = [
            SELECT Step3Complete__c FROM ChatterMigrationLog__c
            WHERE SourceAccount__c = :accB.Id LIMIT 1
        ];
        System.assertEquals(true, updatedLog.Step3Complete__c, 'Step3完了');

        // ChatterMigrated__c = true
        Account updatedAcc = [
            SELECT ChatterMigrated__c FROM Account WHERE Id = :accB.Id
        ];
        System.assertEquals(true, updatedAcc.ChatterMigrated__c, '移行完了フラグ');
    }
}