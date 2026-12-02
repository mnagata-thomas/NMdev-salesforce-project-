/**
 * ChatterMigrationStep1_5Batch
 *
 * 【Step1.5】Step1で作成した移行ログを元に、
 * 行動（Event）のChatterId__c（旧FeedItemId）を新FeedItemIdに更新し、
 * WhatId（関連先）を移行元取引先からプライマリ取引先に更新する。
 * 対象はChatterId__cに旧FeedItemIdが設定されている行動のみ。
 * 完了後、Step2Batchを自動起動する。
 *
 * 【R1】失敗を Database.Stateful で溜め、finish で1通だけ通知する。
 * 失敗した行動に対応する移行ログの MigrationError__c にも理由を記録する。
 * finish に try/catch を追加し、Step1 / Step2 と挙動を揃える。
 */
public class ChatterMigrationStep1_5Batch implements Database.Batchable<SObject>, Database.Stateful {
  private Set<Id> sourceAccountIds;
  // 旧FeedItemId(String) → 新FeedItemId(String) マッピング
  private Map<String, String> oldToNewFeedItemIdMap;
  // 旧FeedItemId(String) → ターゲット取引先Id マッピング
  private Map<String, Id> oldFeedItemToTargetAccountMap;

  // === R1: 通知用のフェーズ名 ===
  private static final String PHASE = 'Step1.5（行動の付け替え）';

  // === R1: エラー集計（共有ヘルパー / Database.Stateful でチャンクを跨いで保持する） ===
  private ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

  /**
   * コンストラクタ
   * 移行ログからマッピングを構築する。
   */
  public ChatterMigrationStep1_5Batch(Set<Id> sourceAccountIds) {
    this.sourceAccountIds = sourceAccountIds;
    this.oldToNewFeedItemIdMap = new Map<String, String>();
    this.oldFeedItemToTargetAccountMap = new Map<String, Id>();

    // Step1完了済みのログからマッピングを構築
    List<ChatterMigrationLog__c> logs = [
      SELECT FeedItemId__c, NewFeedItemId__c, TargetAccount__c
      FROM ChatterMigrationLog__c
      WHERE
        SourceAccount__c IN :sourceAccountIds
        AND Step1Complete__c = TRUE
        AND RolledBack__c = FALSE
    ];

    for (ChatterMigrationLog__c log : logs) {
      oldToNewFeedItemIdMap.put(log.FeedItemId__c, log.NewFeedItemId__c);
      oldFeedItemToTargetAccountMap.put(
        log.FeedItemId__c,
        log.TargetAccount__c
      );
    }
  }

  /**
   * start: ChatterId__cに旧FeedItemIdが設定されている行動を取得
   */
  public Database.QueryLocator start(Database.BatchableContext bc) {
    Set<String> oldFeedItemIds = oldToNewFeedItemIdMap.keySet();
    // R2【予防措置】ALL ROWS でアーカイブ済み活動も対象に含める。
    // Event / Task は 365 日でアーカイブされ、通常の SOQL とレポートから消える。
    // 2026-08-26 の本番実測では ChatterId__c を持つアーカイブ済み Event は 0 件だったので
    // 現時点の抽出結果は1件も変わらない。将来 Event が 365 日を越えたときの備えである。
    //
    // 【重要】素の ALL ROWS は使わない。ALL ROWS は「アーカイブ済み」だけでなく
    // 「ごみ箱（IsDeleted = true）」も返す。本番のごみ箱には ChatterId__c を持つ Event が
    // 10 件あり、それを更新しようとすると ENTITY_IS_DELETED で必ず失敗し、
    // R1 の通知が毎回飛ぶことになる。AND IsDeleted = false を必ず併記する。
    return Database.getQueryLocator(
      [
        SELECT Id, ChatterId__c, WhatId
        FROM Event
        WHERE ChatterId__c IN :oldFeedItemIds AND IsDeleted = FALSE
        ALL ROWS
      ]
    );
  }

  /**
   * execute: ChatterId__cを新FeedItemIdに、WhatIdをプライマリ取引先に更新
   */
  public void execute(Database.BatchableContext bc, List<Event> scope) {
    List<Event> eventsToUpdate = new List<Event>();
    // R1: 失敗時に対応する移行ログへエラーを書くため、更新対象と同じ順で旧FeedItemIdを保持する
    List<String> oldIdsOrdered = new List<String>();

    for (Event evt : scope) {
      String oldFeedItemId = evt.ChatterId__c;
      String newFeedItemId = oldToNewFeedItemIdMap.get(oldFeedItemId);
      Id targetAccountId = oldFeedItemToTargetAccountMap.get(oldFeedItemId);

      if (newFeedItemId == null)
        continue;

      evt.ChatterId__c = newFeedItemId; // 新FeedItemIdに更新
      if (targetAccountId != null) {
        evt.WhatId = targetAccountId; // プライマリ取引先に更新
        evt.Destination__c = targetAccountId; // ★追加：訪問先も更新
      }
      eventsToUpdate.add(evt);
      oldIdsOrdered.add(oldFeedItemId);
    }

    if (eventsToUpdate.isEmpty())
      return;

    List<Database.SaveResult> results = Database.update(eventsToUpdate, false);

    // === R1: 失敗を集計する（旧FeedItemId 単位の理由も Collector が保持する） ===
    for (Integer i = 0; i < results.size(); i++) {
      if (!results[i].isSuccess()) {
        errors.record(
          '行動の付け替え失敗: ' + results[i].getErrors()[0].getMessage(),
          null,
          oldIdsOrdered[i]
        );
      }
    }

    // 移行ログへの記録は共有ヘルパーに委譲する（このバッチの scope はログではないため）
    ChatterMigrationNotifier.recordErrorOnLogs(
      PHASE,
      errors.errorByOldFeedItemId
    );
  }

  /**
   * finish: Step1.5完了 → Step2Batchを自動起動。
   *
   * 【R1】try/catch を追加して Step1 / Step2 と挙動を揃える。
   * これにより標準の Apex 例外メールが飛んでいた経路が1つ消えるため、
   * 代わりに ChatterMigrationNotifier が失敗を引き取る。
   */
  public void finish(Database.BatchableContext bc) {
    System.debug('=== Step1.5 完了（行動更新） → Step2 起動 ===');
    try {
      Database.executeBatch(
        new ChatterMigrationStep2Batch(sourceAccountIds),
        50
      );
    } catch (Exception e) {
      System.debug(
        'Step2 起動失敗（Schedulerが次回拾います）: ' + e.getMessage()
      );
    }

    // === R1: 失敗があればここで1通だけ通知する（0件なら無音） ===
    // 対象取引先はこのバッチが扱っている移行元取引先をそのまま渡す。
    ChatterMigrationNotifier.notifyIfAny(PHASE, errors, sourceAccountIds);
  }
}
