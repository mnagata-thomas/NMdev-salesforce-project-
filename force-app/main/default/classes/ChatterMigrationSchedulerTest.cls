/**
 * ChatterMigrationSchedulerTest
 *
 * Schedulerのセルフヒーリング機能・ジョブ重複防止・全停止の動作を検証する。
 *
 * 【テスト方針】
 * - Test.startTest()/stopTest() 内で Schedulable.execute を直接呼ぶ。
 * - Schedulerが Database.executeBatch を呼んだことは AsyncApexJob を見て検証する。
 * - System.schedule 呼び出しは Test 環境でも CronTrigger に登録されるので、
 *   登録/重複防止/全停止が確認できる。
 */
@isTest
private class ChatterMigrationSchedulerTest {

    /**
     * セルフヒーリング: Step1完了/Step2未完了のLogがある状態で Scheduler を呼ぶと、
     * Step2Batch が起動されること。
     */
    @isTest
    static void testSelfHealingTriggersStep2() {
        // === セットアップ: Step1完了/Step2未完了のLog ===
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        FeedItem oldFi = new FeedItem(ParentId = accB.Id, Body = 'Old', Type = 'TextPost');
        insert oldFi;
        FeedItem newFi = new FeedItem(ParentId = accA.Id, Body = 'Old', Type = 'TextPost');
        insert newFi;

        insert new ChatterMigrationLog__c(
            FeedItemId__c    = oldFi.Id,
            NewFeedItemId__c = newFi.Id,
            SourceAccount__c = accB.Id,
            TargetAccount__c = accA.Id,
            Step1Complete__c = true,
            Step2Complete__c = false,  // ← Step2未完了
            Step3Complete__c = false,
            RolledBack__c    = false
        );

        // === 実行 ===
        Test.startTest();
        new ChatterMigrationScheduler().execute(null);
        Test.stopTest();

        // === 検証: Step2Batch が起動されたこと ===
        List<AsyncApexJob> jobs = [
            SELECT Id, ApexClass.Name, Status
            FROM AsyncApexJob
            WHERE ApexClass.Name = 'ChatterMigrationStep2Batch'
              AND JobType = 'BatchApex'
        ];
        System.assert(jobs.size() > 0,
            'Step1完了/Step2未完了Logがあれば Step2Batch が起動されるべき');
    }

    /**
     * セルフヒーリング: Step2完了/Step3未完了のLogがある状態で Scheduler を呼ぶと、
     * Step3Batch が起動されること。
     */
    @isTest
    static void testSelfHealingTriggersStep3() {
        // === セットアップ ===
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        FeedItem oldFi = new FeedItem(ParentId = accB.Id, Body = 'Old', Type = 'TextPost');
        insert oldFi;
        FeedItem newFi = new FeedItem(ParentId = accA.Id, Body = 'Old', Type = 'TextPost');
        insert newFi;

        insert new ChatterMigrationLog__c(
            FeedItemId__c    = oldFi.Id,
            NewFeedItemId__c = newFi.Id,
            SourceAccount__c = accB.Id,
            TargetAccount__c = accA.Id,
            Step1Complete__c = true,
            Step2Complete__c = true,   // ← Step2完了
            Step3Complete__c = false,  // ← Step3未完了
            RolledBack__c    = false
        );

        // === 実行 ===
        Test.startTest();
        new ChatterMigrationScheduler().execute(null);
        Test.stopTest();

        // === 検証: Step3Batch が起動されたこと ===
        List<AsyncApexJob> jobs = [
            SELECT Id, ApexClass.Name
            FROM AsyncApexJob
            WHERE ApexClass.Name = 'ChatterMigrationStep3Batch'
              AND JobType = 'BatchApex'
        ];
        System.assert(jobs.size() > 0,
            'Step2完了/Step3未完了Logがあれば Step3Batch が起動されるべき');
    }

    /**
     * 新規対象検出: 未完了Logが無く、未移行Accountだけがあれば Step1Batch が起動される。
     */
    @isTest
    static void testNewTargetTriggersStep1() {
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(Name = 'NonPrimary B', MergeCRM__c = accA.CrmCode__c);
        insert accB;

        FeedItem fi = new FeedItem(ParentId = accB.Id, Body = 'Test', Type = 'TextPost');
        insert fi;

        Test.startTest();
        new ChatterMigrationScheduler().execute(null);
        Test.stopTest();

        List<AsyncApexJob> jobs = [
            SELECT Id, ApexClass.Name
            FROM AsyncApexJob
            WHERE ApexClass.Name = 'ChatterMigrationStep1Batch'
              AND JobType = 'BatchApex'
        ];
        System.assert(jobs.size() > 0,
            '未移行Accountがあれば Step1Batch が起動されるべき');
    }

    /**
     * 対象なし: 何も対象が無ければバッチは起動されない（Schedulerの再登録のみ）。
     */
    @isTest
    static void testNoTargetSkipsBatch() {
        // 何もセットアップしない（対象Account無し、Log無し）

        Test.startTest();
        new ChatterMigrationScheduler().execute(null);
        Test.stopTest();

        List<AsyncApexJob> batchJobs = [
            SELECT Id FROM AsyncApexJob
            WHERE ApexClass.Name LIKE 'ChatterMigrationStep%'
              AND JobType = 'BatchApex'
        ];
        System.assertEquals(0, batchJobs.size(),
            '対象なしの場合バッチは起動されないべき');
    }

    /**
     * ジョブ重複防止: scheduleNext を連続で呼んでも CronTrigger は常に1つだけ存在する。
     * （同名 ChatterMigration_Main の物理的一意制約を検証）
     */
    @isTest
    static void testScheduleNextPreventsDuplication() {
        Test.startTest();
        ChatterMigrationScheduler.scheduleNext();
        ChatterMigrationScheduler.scheduleNext();
        ChatterMigrationScheduler.scheduleNext();
        Test.stopTest();

        List<CronTrigger> jobs = [
            SELECT Id, CronJobDetail.Name
            FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'ChatterMigration%'
        ];
        System.assertEquals(1, jobs.size(),
            'scheduleNext を複数回呼んでも ChatterMigration 系ジョブは1つだけ');
        System.assertEquals(ChatterMigrationScheduler.JOB_NAME,
            jobs[0].CronJobDetail.Name,
            'ジョブ名は JOB_NAME 定数で固定');
    }

    /**
     * startNow / stopAll の動作確認。
     */
    @isTest
    static void testStartNowAndStopAll() {
        Test.startTest();
        ChatterMigrationScheduler.startNow();

        Integer afterStart = [
            SELECT COUNT() FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'ChatterMigration%'
        ];
        System.assertEquals(1, afterStart, 'startNow 後にジョブが1つ存在');

        ChatterMigrationScheduler.stopAll();

        Integer afterStop = [
            SELECT COUNT() FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'ChatterMigration%'
              AND State IN ('WAITING', 'ACQUIRED')
        ];
        Test.stopTest();

        System.assertEquals(0, afterStop, 'stopAll 後にジョブは全て削除');
    }

    /**
     * ChatterMigrated__c=true のAccountは Scheduler に拾われない（再ピック防止）。
     */
    @isTest
    static void testCompletedAccountIsSkipped() {
        Account accA = new Account(Name = 'Primary A');
        insert accA;
        accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];

        Account accB = new Account(
            Name = 'Already Migrated',
            MergeCRM__c = accA.CrmCode__c,
            ChatterMigrated__c = true    // ← 既に移行済み
        );
        insert accB;

        Test.startTest();
        new ChatterMigrationScheduler().execute(null);
        Test.stopTest();

        List<AsyncApexJob> jobs = [
            SELECT Id FROM AsyncApexJob
            WHERE ApexClass.Name = 'ChatterMigrationStep1Batch'
              AND JobType = 'BatchApex'
        ];
        System.assertEquals(0, jobs.size(),
            'ChatterMigrated__c=true のAccountは Step1 起動の対象にならない');
    }
}
