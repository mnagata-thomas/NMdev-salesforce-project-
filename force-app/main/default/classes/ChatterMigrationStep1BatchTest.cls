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

    /**
     * 冪等性ガード検証:
     * 既に ChatterMigrationLog__c に登録済みの旧FeedItemは Step1 で再複製されないこと。
     * Schedulerのセルフヒーリングで同じAccountが2回拾われても重複FeedItemを
     * 生成しないことを保証する。
     */
    @isTest
    static void testIdempotencyGuard() {
        Account accA = [SELECT Id, CrmCode__c FROM Account WHERE Name = 'Primary A'];
        Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];

        // 既存FeedItemのうち2件分、既存ログを先に作っておく（過去に移行済みの状態）
        List<FeedItem> existingFeeds = [
            SELECT Id FROM FeedItem WHERE ParentId = :accB.Id LIMIT 2
        ];
        List<ChatterMigrationLog__c> preLogs = new List<ChatterMigrationLog__c>();
        for (FeedItem fi : existingFeeds) {
            // ダミーの新FeedItemを先に作って既存ログに紐付ける
            FeedItem dummy = new FeedItem(ParentId = accA.Id, Body = 'pre', Type = 'TextPost');
            insert dummy;
            preLogs.add(new ChatterMigrationLog__c(
                FeedItemId__c    = fi.Id,
                NewFeedItemId__c = dummy.Id,
                SourceAccount__c = accB.Id,
                TargetAccount__c = accA.Id,
                Step1Complete__c = true,
                Step2Complete__c = false,
                Step3Complete__c = false,
                RolledBack__c    = false
            ));
        }
        insert preLogs;

        Set<Id> sourceIds = new Set<Id>{ accB.Id };

        Test.startTest();
        Database.executeBatch(new ChatterMigrationStep1Batch(sourceIds), 200);
        Test.stopTest();

        // 既存Log 2件 + 新規Log 3件 = 計5件のはず（重複生成されていない）
        Integer logCount = [
            SELECT COUNT()
            FROM ChatterMigrationLog__c
            WHERE SourceAccount__c = :accB.Id
        ];
        System.assertEquals(5, logCount,
            '既存Log 2件 + 新規 3件 = 5件。Step1 で再複製されないことが冪等性ガード');

        // プライマリ側のFeedItem件数は ダミー2件 + 新規3件 = 5件
        Integer newFeedCount = [
            SELECT COUNT() FROM FeedItem
            WHERE ParentId = :accA.Id
        ];
        System.assertEquals(5, newFeedCount,
            'プライマリ側FeedItem: ダミー2件 + 新規3件 = 5件（冪等性ガードで重複なし）');
    }
}