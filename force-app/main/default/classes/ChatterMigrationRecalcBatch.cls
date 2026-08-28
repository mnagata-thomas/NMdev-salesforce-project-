/**
 * ChatterMigrationRecalcBatch
 *
 * 【R2】マージ可否判定に使う2つのカウンタを毎日0:00に全件再集計する。
 *
 * 目的は「フローの発火に依存しない整合」である。
 * 取引先のマージ（削除）ではレコードトリガーフローが発火しないため、
 * セカンダリが消えてもプライマリの件数が減らない穴がある。
 * 発火の有無に関係なく実データから数え直すことで、この穴を埋める。
 *
 * ChatterMigrationScheduler（毎分のチェーン）とは**独立**に動かす。
 * 移行チェーンに再集計の負荷を持ち込まないため。
 *
 * Database.Batchable と Schedulable を兼用しているので、System.schedule 1本で登録できる。
 *
 *   ChatterMigrationRecalcBatch.scheduleDaily();
 */
public class ChatterMigrationRecalcBatch implements Database.Batchable<SObject>, Database.Stateful, Schedulable {
  /** スケジュールジョブ名。設定 > Apex ジョブのスケジュールに表示される。 */
  public static final String JOB_NAME = 'ChatterMigrationRecalcBatch';

  /** 毎日0:00。本番の CronTrigger 実測で0時台は空いていることを確認済み（2026-08-26）。 */
  public static final String CRON_EXP = '0 0 0 * * ?';

  /** 対象は本番実測で227件程度。200で2チャンク。 */
  public static final Integer SCOPE_SIZE = 200;

  private static final String PHASE = 'カウンタの日次再集計';

  // Database.Stateful でチャンクを跨いで保持する
  private Integer updatedCount = 0;
  private ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

  /** 毎日0:00で登録する。既に同名ジョブがある場合は例外になるので、呼ぶ前に確認すること。 */
  public static String scheduleDaily() {
    return System.schedule(
      JOB_NAME,
      CRON_EXP,
      new ChatterMigrationRecalcBatch()
    );
  }

  /** Schedulable: 0:00に起動されてバッチを投げる。 */
  public void execute(SchedulableContext sc) {
    Database.executeBatch(new ChatterMigrationRecalcBatch(), SCOPE_SIZE);
  }

  /**
   * start: マージCRMコードが入っている取引先を全件取る。
   * プライマリ（自分指し）もセカンダリも含む。どちらも MergeCRM__c が
   * 「プライマリの CrmCode__c」なので、Apex 側でプライマリを判定する必要はない。
   */
  public Database.QueryLocator start(Database.BatchableContext bc) {
    return Database.getQueryLocator(
      [
        SELECT Id, CrmCode__c, MergeCRM__c
        FROM Account
        WHERE MergeCRM__c != NULL
      ]
    );
  }

  public void execute(Database.BatchableContext bc, List<Account> scope) {
    Set<String> primaryCrmCodes = new Set<String>();
    for (Account a : scope) {
      if (String.isNotBlank(a.MergeCRM__c)) {
        primaryCrmCodes.add(a.MergeCRM__c);
      }
    }
    updatedCount += ChatterMigrationCounterRecalc.recalcByPrimaryCrmCodes(
      primaryCrmCodes,
      errors
    );
  }

  public void finish(Database.BatchableContext bc) {
    System.debug(
      '=== カウンタ日次再集計 完了: 更新 ' +
        updatedCount +
        ' 件 / 失敗 ' +
        errors.failureCount +
        ' 件 ==='
    );
    ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
  }
}
