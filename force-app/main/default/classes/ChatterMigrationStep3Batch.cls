/**
 * ChatterMigrationStep3Batch
 *
 * 【Step3】Step2完了済みのログを元に、旧FeedItemを削除する。
 * FeedItemを削除すると紐づくFeedComment・FeedAttachmentも
 * カスケード削除される。
 * 全件完了後、ソース取引先のChatterMigrated__cをtrueに設定し、
 * 1分後にSchedulerを再登録して次の対象をチェックする。
 *
 * 【R1】失敗を Database.Stateful で溜め、finish で1通だけ通知する。
 * 旧FeedItemの削除失敗は既存のログ更新に相乗りして MigrationError__c に記録する。
 * Account 更新の失敗はログに紐づかないため通知のみ。
 */
public class ChatterMigrationStep3Batch implements Database.Batchable<SObject>, Database.Stateful {
  private Set<Id> sourceAccountIds;

  // === R1: 通知用のフェーズ名 ===
  private static final String PHASE = 'Step3（旧投稿の削除）';

  // === R1: エラー集計（共有ヘルパー / Database.Stateful でチャンクを跨いで保持する） ===
  private ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

  public ChatterMigrationStep3Batch(Set<Id> sourceAccountIds) {
    this.sourceAccountIds = sourceAccountIds;
  }

  /**
   * start: Step2完了済み かつ Step3未完了のログを取得
   */
  public Database.QueryLocator start(Database.BatchableContext bc) {
    return Database.getQueryLocator(
      [
        SELECT
          Id,
          FeedItemId__c,
          NewFeedItemId__c,
          SourceAccount__c,
          TargetAccount__c,
          MigrationError__c
        FROM ChatterMigrationLog__c
        WHERE
          SourceAccount__c IN :sourceAccountIds
          AND Step2Complete__c = TRUE
          AND Step3Complete__c = FALSE
          AND RolledBack__c = FALSE
      ]
    );
  }

  /**
   * execute: 旧FeedItemを削除し、ログのStep3フラグを更新
   */
  public void execute(
    Database.BatchableContext bc,
    List<ChatterMigrationLog__c> scope
  ) {
    // 旧FeedItemIdを収集
    Set<Id> oldFeedItemIds = new Set<Id>();
    // R1: 移行元取引先の解決用
    Map<Id, Id> sourceAccountByOldFeedItemId = new Map<Id, Id>();
    for (ChatterMigrationLog__c log : scope) {
      Id oldId = (Id) log.FeedItemId__c;
      oldFeedItemIds.add(oldId);
      sourceAccountByOldFeedItemId.put(oldId, log.SourceAccount__c);
    }

    // 旧FeedItemを取得して削除
    List<FeedItem> oldFeedItems = [
      SELECT Id
      FROM FeedItem
      WHERE Id IN :oldFeedItemIds
    ];

    if (!oldFeedItems.isEmpty()) {
      List<Database.DeleteResult> results = Database.delete(
        oldFeedItems,
        false
      );
      for (Integer i = 0; i < results.size(); i++) {
        if (!results[i].isSuccess()) {
          // R1
          errors.record(
            '旧投稿の削除失敗: ' + results[i].getErrors()[0].getMessage(),
            sourceAccountByOldFeedItemId.get(oldFeedItems[i].Id),
            String.valueOf(oldFeedItems[i].Id)
          );
        }
      }
    }

    // ログ更新（partial success 許可で1件失敗による全件ロールバックを防止）
    // R1: 失敗理由をこの更新に相乗りさせる（DMLは増やさない）。
    // Step3Complete__c は既存挙動のまま true にする（R1では挙動を変えない）。
    for (ChatterMigrationLog__c log : scope) {
      log.Step3Complete__c = true;
      String oldFi = String.valueOf((Id) log.FeedItemId__c);
      if (errors.has(oldFi)) {
        // Text(255) なので必ず切り詰める
        log.MigrationError__c = (PHASE +
          ' 失敗: ' +
          errors.errorFor(oldFi))
          .abbreviate(255);
      }
    }
    List<Database.SaveResult> logResults = Database.update(scope, false);
    for (Integer i = 0; i < logResults.size(); i++) {
      if (!logResults[i].isSuccess()) {
        // R1: ログ自体が更新できていないので記録先はメール通知のみ
        errors.record(
          '移行ログの更新失敗: ' + logResults[i].getErrors()[0].getMessage(),
          scope[i].SourceAccount__c
        );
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

    // R2: 完了フラグの更新に失敗した取引先。試行回数の加算対象になる。
    Set<Id> flagFailedAccountIds = new Set<Id>();

    if (!accountsToUpdate.isEmpty()) {
      // partial=false: 1件失敗でも他Accountは確実に完了フラグを立てる
      List<Database.SaveResult> accResults = Database.update(
        accountsToUpdate,
        false
      );
      collectAccountFailures(
        accResults,
        accountsToUpdate,
        flagFailedAccountIds
      );
    }

    System.debug('=== Step3 完了 → ChatterMigrated__c 設定済み ===');

    // 1分後にSchedulerを再登録（次の対象をチェック）
    try {
      ChatterMigrationScheduler.scheduleNext();
      System.debug('=== 1分後にScheduler再登録 ===');
    } catch (Exception e) {
      System.debug('Scheduler 再登録失敗: ' + e.getMessage());
    }

    // === R2: 自動再試行の歯止め と マージ可否の即時整合 ===
    // Scheduler の再登録より後に置き、さらに try/catch で囲む。
    // ここで未捕捉の例外が出ると finish のトランザクションごと巻き戻り、
    // 直前の System.schedule まで取り消されてチェーンが止まるため。
    try {
      // 完了フラグが立たないと Scheduler が毎分同じ取引先を拾い続け、そのたびに通知が飛ぶ。
      // 失敗回数を数え、上限に達したら候補から外す（0件なら何もしない）。
      ChatterMigrationCounterRecalc.registerFailedAttempts(
        flagFailedAccountIds
      );
      // 移行完了と同時にプライマリの2カウンタを数え直し、MergeagbleFlag__c を正しくする。
      ChatterMigrationCounterRecalc.recalcBySourceAccountIds(sourceAccountIds);
    } catch (Exception e) {
      System.debug('R2 の後処理に失敗: ' + e.getMessage());
    }

    // === R1: 失敗があればここで1通だけ通知する（0件なら無音） ===
    // Scheduler の再登録より後に呼ぶことで、通知側の不調でチェーンが止まらないようにする。
    ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
  }

  /**
   * R2: 取引先更新の失敗を集計する。
   *
   * finish から切り出しているのは**テストから失敗分岐を通せるようにするため**である。
   * バッチ経由では DML 失敗を意図的に起こせないので、偽の Database.SaveResult
   * （JSON.deserialize で生成）を直接渡して検証する。
   */
  @TestVisible
  private void collectAccountFailures(
    List<Database.SaveResult> accResults,
    List<Account> accountsToUpdate,
    Set<Id> flagFailedAccountIds
  ) {
    for (Integer i = 0; i < accResults.size(); i++) {
      if (accResults[i].isSuccess()) {
        continue;
      }
      // R1: ログに紐づかないため記録先はメール通知のみ
      errors.record(
        '移行完了フラグの更新失敗: ' +
        accResults[i].getErrors()[0].getMessage(),
        accountsToUpdate[i].Id
      );
      flagFailedAccountIds.add(accountsToUpdate[i].Id);
    }
  }
}
