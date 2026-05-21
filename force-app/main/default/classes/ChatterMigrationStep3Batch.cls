/**
 * ChatterMigrationStep3Batch
 *
 * 【Step3】Step2完了済みのログを元に、旧FeedItemを削除する。
 * FeedItemを削除すると紐づくFeedComment・FeedAttachmentも
 * カスケード削除される。
 * 全件完了後、ソース取引先のChatterMigrated__cをtrueに設定し、
 * 1分後にSchedulerを再登録して次の対象をチェックする。
 */
public class ChatterMigrationStep3Batch implements Database.Batchable<SObject>, Database.Stateful {

    private Set<Id> sourceAccountIds;

    public ChatterMigrationStep3Batch(Set<Id> sourceAccountIds) {
        this.sourceAccountIds = sourceAccountIds;
    }

    /**
     * start: Step2完了済み かつ Step3未完了のログを取得
     */
    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, FeedItemId__c, NewFeedItemId__c,
                   SourceAccount__c, TargetAccount__c
            FROM ChatterMigrationLog__c
            WHERE SourceAccount__c IN :sourceAccountIds
              AND Step2Complete__c = true
              AND Step3Complete__c = false
              AND RolledBack__c = false
        ]);
    }

    /**
     * execute: 旧FeedItemを削除し、ログのStep3フラグを更新
     */
    public void execute(Database.BatchableContext bc, List<ChatterMigrationLog__c> scope) {

        // 旧FeedItemIdを収集
        Set<Id> oldFeedItemIds = new Set<Id>();
        for (ChatterMigrationLog__c log : scope) {
            oldFeedItemIds.add((Id) log.FeedItemId__c);
        }

        // 旧FeedItemを取得して削除
        List<FeedItem> oldFeedItems = [
            SELECT Id FROM FeedItem WHERE Id IN :oldFeedItemIds
        ];

        if (!oldFeedItems.isEmpty()) {
            List<Database.DeleteResult> results = Database.delete(oldFeedItems, false);
            for (Integer i = 0; i < results.size(); i++) {
                if (!results[i].isSuccess()) {
                    System.debug('FeedItem delete failed: '
                        + results[i].getErrors()[0].getMessage()
                        + ' | Id: ' + oldFeedItems[i].Id);
                }
            }
        }

        // ログ更新（partial success 許可で1件失敗による全件ロールバックを防止）
        for (ChatterMigrationLog__c log : scope) {
            log.Step3Complete__c = true;
        }
        List<Database.SaveResult> logResults = Database.update(scope, false);
        for (Integer i = 0; i < logResults.size(); i++) {
            if (!logResults[i].isSuccess()) {
                System.debug('Log update 失敗（Step3Complete）: '
                    + logResults[i].getErrors()[0].getMessage()
                    + ' | LogId: ' + scope[i].Id);
            }
        }
    }

    /**
     * finish: 完了フラグ設定 → 1分後にSchedulerを再登録。
     *
     * 【最重要】Account 更新を partial=false で行う。
     * 1件でも失敗（バリデーション、レコードロック等）でロールバックすると
     * ChatterMigrated__c=false のままになり、Scheduler が同じAccountを
     * 次サイクルで再ピックする無限ループに陥る。これを物理的に防止する。
     */
    public void finish(Database.BatchableContext bc) {

        // ソース取引先のChatterMigrated__cをtrueに設定
        List<Account> accountsToUpdate = [
            SELECT Id, ChatterMigrated__c
            FROM Account
            WHERE Id IN :sourceAccountIds
        ];

        for (Account a : accountsToUpdate) {
            a.ChatterMigrated__c = true;
        }

        if (!accountsToUpdate.isEmpty()) {
            // partial=false: 1件失敗でも他Accountは確実に完了フラグを立てる
            List<Database.SaveResult> accResults = Database.update(accountsToUpdate, false);
            for (Integer i = 0; i < accResults.size(); i++) {
                if (!accResults[i].isSuccess()) {
                    System.debug('Account.ChatterMigrated__c 更新失敗（次サイクルで再試行）: '
                        + accResults[i].getErrors()[0].getMessage()
                        + ' | AccountId: ' + accountsToUpdate[i].Id);
                }
            }
        }

        System.debug('=== Step3 完了 → ChatterMigrated__c 設定済み ===');

        // 1分後にSchedulerを再登録（次の対象をチェック）
        try {
            ChatterMigrationScheduler.scheduleNext();
            System.debug('=== 1分後にScheduler再登録 ===');
        } catch (Exception e) {
            System.debug('Scheduler 再登録失敗: ' + e.getMessage());
        }
    }
}