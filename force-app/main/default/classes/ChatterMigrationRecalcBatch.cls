/**
 * ChatterMigrationRecalcBatch
 *
 * 【R2】マージ可否判定に使う2つのカウンタを毎日0:00に全件再集計する。
 * 【R3】あわせて ChatterRollbackInProgress__c の滞留フラグを掃除する。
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

  // R3: 滞留フラグの掃除件数。テストからも確認する。
  @TestVisible
  private static Integer lastStaleFlagsCleared = 0;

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

    // R3: 滞留フラグの掃除。再集計が失敗していても必ず実施する。
    try {
      clearStaleRollbackFlags();
    } catch (Exception e) {
      System.debug('滞留フラグの掃除に失敗: ' + e.getMessage());
      errors.record('滞留フラグの掃除に失敗: ' + e.getMessage(), null);
    }

    ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
  }

  /**
   * 【R3】ChatterRollbackInProgress__c の滞留フラグを掃除する。
   *
   * ロールバックが異常終了するとフラグが true のまま残り、
   * **その取引先が静かに移行対象外になる**（Scheduler の候補・セルフヒーリング・
   * MergeagbleFlag__c の3経路から外れる）。誰も気づけない失敗の仕方なので、
   * 日次バッチで自動的に戻す。差分仕様書 5.3(4) の「注意点2」の保険である。
   *
   * 【新しいジョブは増やさない】
   * 専用のジョブを作るのではなく既存の日次バッチに寄せる方針（カスタム
   * オブジェクト・設定・ジョブを増やさない制約）。
   *
   * 【安全のため実行中は触らない】
   * ロールバックが実行中、または待機ジョブが登録済みのときは何もしない。
   * 走っている最中にフラグを落とすと、まさにそれが防いでいる再移行が起きる。
   */
  @TestVisible
  private static Integer clearStaleRollbackFlags() {
    lastStaleFlagsCleared = 0;

    Integer runningRollbacks = [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        JobType = 'BatchApex'
        AND Status IN ('Queued', 'Preparing', 'Processing', 'Holding')
        AND ApexClass.Name = 'ChatterMigrationRollbackBatch'
    ];
    if (runningRollbacks > 0) {
      System.debug(
        'ロールバックが ' +
          runningRollbacks +
          ' 件実行中 → 滞留フラグの掃除はスキップ'
      );
      return 0;
    }
    if (ChatterMigrationRollbackWaiter.isPending()) {
      System.debug(
        'ロールバックの待機ジョブが登録済み → 滞留フラグの掃除はスキップ'
      );
      return 0;
    }

    List<Account> stale = [
      SELECT Id, Name
      FROM Account
      WHERE ChatterRollbackInProgress__c = TRUE
      LIMIT 10000
    ];
    if (stale.isEmpty()) {
      return 0;
    }

    List<Account> toUpdate = new List<Account>();
    for (Account a : stale) {
      toUpdate.add(
        new Account(Id = a.Id, ChatterRollbackInProgress__c = false)
      );
    }

    List<Database.SaveResult> results = Database.update(toUpdate, false);
    Integer cleared = 0;
    for (Database.SaveResult r : results) {
      if (r.isSuccess()) {
        cleared++;
      } else {
        System.debug(
          '滞留フラグの解除に失敗: ' +
            r.getErrors()[0].getMessage() +
            ' | Id=' +
            r.getId()
        );
      }
    }
    lastStaleFlagsCleared = cleared;
    System.debug(
      '=== 滞留していた ChatterRollbackInProgress__c を解除: ' +
        cleared +
        ' 件（実行中のロールバックなし） ==='
    );
    return cleared;
  }
}
