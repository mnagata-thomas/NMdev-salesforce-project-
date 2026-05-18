/**
 * ChatterMigrationRollbackBatch
 *
 * 指定したFeedItemIdセットに基づいてChatter移行をロールバックする。
 * Step3完了済み（旧FeedItem削除済み）の場合：
 *   新FeedItemの内容で旧取引先にFeedItemを再作成し、新FeedItemを削除。
 * Step3未完了（旧FeedItem残存）の場合：
 *   新FeedItemを削除するだけで元に戻る。
 * ログのRolledBack__cをtrueに設定する。
 */
public class ChatterMigrationRollbackBatch implements Database.Batchable<SObject> {

    private Set<String> targetFeedItemIds;

    /**
     * コンストラクタ
     * ロールバック対象の旧FeedItemIdをテキストのセットで受け取る。
     */
    public ChatterMigrationRollbackBatch(Set<String> feedItemIds) {
        this.targetFeedItemIds = feedItemIds;
    }

    /**
     * start: 対象ログを取得
     */
    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, FeedItemId__c, NewFeedItemId__c,
                   SourceAccount__c, TargetAccount__c,
                   Step3Complete__c
            FROM ChatterMigrationLog__c
            WHERE FeedItemId__c IN :targetFeedItemIds
              AND RolledBack__c = false
        ]);
    }

    /**
     * execute: ロールバック処理
     */
    public void execute(Database.BatchableContext bc, List<ChatterMigrationLog__c> scope) {

        Set<Id> newFeedItemIds = new Set<Id>();
        for (ChatterMigrationLog__c log : scope) {
            if (String.isNotBlank(log.NewFeedItemId__c)) {
                newFeedItemIds.add((Id) log.NewFeedItemId__c);
            }
        }

        // Step3完了済みのログ → 旧取引先にFeedItemを再作成
        List<FeedItem> feedsToRecreate = new List<FeedItem>();
        Map<Id, ChatterMigrationLog__c> newIdToLogMap = new Map<Id, ChatterMigrationLog__c>();

        for (ChatterMigrationLog__c log : scope) {
            if (log.Step3Complete__c && String.isNotBlank(log.NewFeedItemId__c)) {
                newIdToLogMap.put((Id) log.NewFeedItemId__c, log);
            }
        }

        if (!newIdToLogMap.isEmpty()) {
            List<FeedItem> newFeedItems = [
                SELECT Id, Body, Title, Type, LinkUrl, IsRichText,
                       CreatedById, CreatedDate
                FROM FeedItem
                WHERE Id IN :newIdToLogMap.keySet()
            ];

            for (FeedItem newFi : newFeedItems) {
                ChatterMigrationLog__c log = newIdToLogMap.get(newFi.Id);
                FeedItem recreated = new FeedItem();
                recreated.ParentId    = log.SourceAccount__c; // 元の取引先
                recreated.Body        = newFi.Body;
                recreated.Title       = newFi.Title;
                recreated.Type        = newFi.Type;
                recreated.LinkUrl     = newFi.LinkUrl;
                recreated.IsRichText  = newFi.IsRichText;
                recreated.CreatedById = newFi.CreatedById;
                recreated.CreatedDate = newFi.CreatedDate;
                feedsToRecreate.add(recreated);
            }

            if (!feedsToRecreate.isEmpty()) {
                Database.insert(feedsToRecreate, false);
            }
        }

        // 新FeedItemを削除
        if (!newFeedItemIds.isEmpty()) {
            List<FeedItem> newFeeds = [
                SELECT Id FROM FeedItem WHERE Id IN :newFeedItemIds
            ];
            if (!newFeeds.isEmpty()) {
                Database.delete(newFeeds, false);
            }
        }

        // ログ更新
        for (ChatterMigrationLog__c log : scope) {
            log.RolledBack__c = true;
        }
        update scope;
    }

    public void finish(Database.BatchableContext bc) {
        System.debug('=== ロールバック完了 ===');
    }
}