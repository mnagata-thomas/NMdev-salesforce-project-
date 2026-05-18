@isTest
private class ChatterMigrationStep2BatchTest {

    @TestSetup
    static void setup() {
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        // FeedItem作成
        FeedItem fi = new FeedItem(ParentId = accB.Id, Body = 'Test post', Type = 'TextPost');
        insert fi;

        // FeedComment作成
        FeedComment fc = new FeedComment(FeedItemId = fi.Id, CommentBody = 'Test comment');
        insert fc;

        // Step1のログを手動作成（Step2のテスト用）
        FeedItem newFi = new FeedItem(ParentId = accA.Id, Body = 'Test post', Type = 'TextPost');
        insert newFi;

        insert new ChatterMigrationLog__c(
            FeedItemId__c    = fi.Id,
            NewFeedItemId__c = newFi.Id,
            SourceAccount__c = accB.Id,
            TargetAccount__c = accA.Id,
            Step1Complete__c = true,
            Step2Complete__c = false,
            Step3Complete__c = false,
            RolledBack__c    = false
        );
    }

    @isTest
    static void testStep2Migration() {
        Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];
        Set<Id> sourceIds = new Set<Id>{ accB.Id };

        Test.startTest();
        Database.executeBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
        Test.stopTest();

        // ログのStep2完了を確認
        ChatterMigrationLog__c log = [
            SELECT Step2Complete__c, NewFeedItemId__c
            FROM ChatterMigrationLog__c
            WHERE SourceAccount__c = :accB.Id
            LIMIT 1
        ];
        System.assertEquals(true, log.Step2Complete__c, 'Step2完了フラグ');

        // 新FeedItemにFeedCommentが移行されていること
        List<FeedComment> newComments = [
            SELECT Id FROM FeedComment
            WHERE FeedItemId = :log.NewFeedItemId__c
        ];
        System.assert(newComments.size() > 0, 'コメントが移行されるべき');
    }
}