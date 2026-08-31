/**
 * ChatterMigrationScheduler
 *
 * 1分ごとにチェーン実行されるOrchestrator。
 *
 * 【役割】
 * 1. セルフヒーリング: Step1完了/Step2未完了 のLogが残っていれば Step2 を起動。
 *                      Step2完了/Step3未完了 のLogが残っていれば Step3 を起動。
 *                      これにより、各Batchのfinish→次Batch起動が失敗しても
 *                      次のScheduler実行で続きから再開できる。
 * 2. 新規対象検出: 未移行のAccount（MergeCRM__c 設定済 かつ CrmCode__c と異なる）を
 *                  検出し、Step1Batch を起動する。
 * 3. 待機: 対象が一切なくても1分後に自身を再登録し、常時チェーン動作する。
 *
 * 【重複ジョブ防止】
 * - ジョブ名を JOB_NAME 固定文字列にすることで、System.schedule の名前一意制約により
 *   重複登録は不可能になる（過去ジョブ名にDatetime値を含めていたため大量ジョブ発生した事故への対策）。
 * - scheduleNext() は実行前に同名・類似名(LIKE)の既存ジョブを必ず abort する。
 * - System.schedule は同名ジョブがあると例外を投げるため、try/catchで安全にハンドル。
 */
public class ChatterMigrationScheduler implements Schedulable {
  // 固定ジョブ名（重複登録を物理的に防止する）
  public static final String JOB_NAME = 'ChatterMigration_Main';
  // 互換のため過去名のプレフィックスもクリーンアップ対象に含める
  public static final String LEGACY_JOB_PREFIX = 'ChatterMigration_';

  /**
   * execute: スケジュール実行時のメインメソッド
   * 優先順位: (0) 二重起動ガード → (i) Step2/3 のセルフヒーリング → (ii) 新規Step1起動 → (iii) 待機
   */
  public void execute(SchedulableContext sc) {
    // 本体が途中で例外終了しても、finally で必ず次回（1分後）を再スケジュールする。
    // これにより連鎖（チェーン）が途切れない。
    // さらに登録するCron式は時・日・月を * にした繰り返し式のため、万一この
    // トランザクションごとロールバックする致命的失敗やジョブ消滅が起きても、
    // 直前に登録済みの繰り返しジョブが最大1時間後に同じ分で自動再発火して復旧する。
    try {
      // === (0) 二重起動ガード ===
      // 前回起動したバッチが1分以内に終わらず実行中の場合、フラグ未更新の同じ対象へ
      // 重複してバッチを起動しうる。ChatterMigration系バッチが実行中
      // (Queued/Preparing/Processing/Holding)なら今回の起動はスキップする。
      // また ChatterMigrationRollbackBatch 実行中も起動しない。ロールバックは
      // ログの RolledBack__c を順次立てていくため、途中で移行チェーンが動くと
      // まだ false のログを拾って再移行してしまう（巻き戻しと再移行の競合）。
      // （早期returnしても finally で次回再スケジュールは実行される）
      Integer activeMigrationBatches = [
        SELECT COUNT()
        FROM AsyncApexJob
        WHERE
          JobType = 'BatchApex'
          AND Status IN ('Queued', 'Preparing', 'Processing', 'Holding')
          AND ApexClass.Name IN (
            'ChatterMigrationStep1Batch',
            'ChatterMigrationStep1_5Batch',
            'ChatterMigrationStep2Batch',
            'ChatterMigrationStep3Batch',
            'ChatterMigrationRollbackBatch'
          )
      ];
      if (activeMigrationBatches > 0) {
        System.debug(
          '=== 既に ChatterMigration バッチが ' +
            activeMigrationBatches +
            ' 件実行中 → 今回の起動はスキップ（次の分に再評価） ==='
        );
        return;
      }

      // 【R3で追加】待機中のロールバックがあれば、新規のチェーンを起動しない。
      //
      // 待機ジョブ（ChatterMigrationRollbackWaiter）は「実行中の移行バッチが空くのを
      // 待っている」状態である。ここで新しいチェーンを起動すると待機が永久に終わらない。
      //
      // 【AsyncApexJob では検知できない】
      // System.schedule しただけの Schedulable は AsyncApexJob に存在しない。
      // 発火して初めて AsyncApexJob（JobType = 'ScheduledApex'）になる。
      // したがって CronTrigger を見る。ここを AsyncApexJob にすると永久に0件になり、
      // Scheduler が毎分チェーンを起動し続けて待機が終わらない（差分仕様書 5.3(3)）。
      //
      // State != 'DELETED' は既知の落とし穴への対応。abortJob 後の CronTrigger は
      // DELETED 状態で残るため、これを「待機中」と誤認すると永久にチェーンが止まる。
      if (ChatterMigrationRollbackWaiter.isPending()) {
        System.debug(
          '=== ロールバックの待機ジョブが登録済み → 今回の起動はスキップ（次の分に再評価） ==='
        );
        return;
      }

      // === (i) セルフヒーリング: 中途半端なLogがあれば続きを起動 ===
      // Step1完了/Step2未完了 のログがあれば Step1.5 を起動。
      // Step1.5 は Event.ChatterId__c / WhatId / Destination__c の付け替えを行い、
      // 完了後に自動的に Step2 を起動する設計。
      // Step1.5 は冪等（既に付け替え済みのEventは IN句に含まれないので再実行も安全）。
      // R3: ロールバック中の取引先は拾わない。
      // 巻き戻しの最中にセルフヒーリングが動くと、まだ RolledBack__c = false の
      // ログを移行側が拾って再移行してしまう。
      List<ChatterMigrationLog__c> step2Pending = [
        SELECT Id, SourceAccount__c
        FROM ChatterMigrationLog__c
        WHERE
          Step1Complete__c = TRUE
          AND Step2Complete__c = FALSE
          AND RolledBack__c = FALSE
          AND SourceAccount__r.ChatterRollbackInProgress__c = FALSE
        LIMIT 1
      ];
      if (!step2Pending.isEmpty()) {
        Set<Id> sourceIds = collectSourceAccountIds(step2Pending);
        System.debug(
          '=== セルフヒーリング: Step1.5 起動（対象Account ' +
            sourceIds.size() +
            ' 件） ==='
        );
        safelyExecuteBatch(new ChatterMigrationStep1_5Batch(sourceIds), 200);
        return; // 次回再スケジュールは finally で実行される
      }

      // Step2完了/Step3未完了 のログがあれば Step3 を起動
      // R3: ロールバック中の取引先は拾わない（Step1.5 判定と同じ理由）
      List<ChatterMigrationLog__c> step3Pending = [
        SELECT Id, SourceAccount__c
        FROM ChatterMigrationLog__c
        WHERE
          Step2Complete__c = TRUE
          AND Step3Complete__c = FALSE
          AND RolledBack__c = FALSE
          AND SourceAccount__r.ChatterRollbackInProgress__c = FALSE
        LIMIT 1
      ];
      if (!step3Pending.isEmpty()) {
        Set<Id> sourceIds = collectSourceAccountIds(step3Pending);
        System.debug(
          '=== セルフヒーリング: Step3 起動（対象Account ' +
            sourceIds.size() +
            ' 件） ==='
        );
        safelyExecuteBatch(new ChatterMigrationStep3Batch(sourceIds), 200);
        return; // 次回再スケジュールは finally で実行される
      }

      // === (ii) 新規対象検出 → Step1 起動 ===
      // 【ピック条件】
      //   ソース側: MergeCRM__c != null AND MergeCRM__c != CrmCode__c AND ChatterMigrated__c = false
      //   プライマリ側: 上記の MergeCRM__c が指す CrmCode__c を持ち、
      //                  かつ そのプライマリの MergeCRM__c = 自分の CrmCode__c
      //                  (= 「マージ先として確定」されている)
      // 双方向の同意がない場合は移行を実施しない（安全機構）。
      // R2: 絞り込みを数式項目 ChatterMigrationTarget__c に寄せる。
      //   従来の MergeCRM__c != null は「自分指しのプライマリ」まで拾ってしまい、
      //   本番実測では候補枠1000件のうち227件をプライマリが占めていた。
      //   ChatterMigrationTarget__c = AND(NOT(ISBLANK(MergeCRM__c)), MergeCRM__c <> CrmCode__c)
      //   なので、この変更で候補枠の使用が 227 → 0 になる。
      // R2: 自動再試行の上限を超えた取引先は候補から外す。
      //   完了フラグが立たない原因が恒久的だと毎分チェーンが回り通知が飛び続けるため。
      //   上限の定義箇所は ChatterMigrationCounterRecalc.RETRY_LIMIT の1箇所だけにする。
      //   null は「まだ1度も失敗していない」なので必ず候補に含める（SOQL の比較は null を除外する）。
      // R3: ロールバック中の取引先は候補から外す。ChatterRollbackInProgress__c は
      //   既定値 false のチェックボックスなので、null を気にする必要はない
      //   （既定値ありのチェックボックスは既存レコードにも false が入る）。
      Integer retryLimit = ChatterMigrationCounterRecalc.RETRY_LIMIT;
      List<Account> candidates = [
        SELECT Id, CrmCode__c, MergeCRM__c
        FROM Account
        WHERE
          ChatterMigrationTarget__c = TRUE
          AND ChatterMigrated__c = FALSE
          AND ChatterRollbackInProgress__c = FALSE
          AND (ChatterMigrationAttemptCount__c = NULL
          OR ChatterMigrationAttemptCount__c < :retryLimit)
        ORDER BY LastModifiedDate ASC
        LIMIT 1000
      ];

      // ソース候補（自Accountを指さないもの）と、それらが要求するターゲットCrmCode__c群
      Set<String> wantedPrimaryCrmCodes = new Set<String>();
      List<Account> sourceCandidates = new List<Account>();
      for (Account a : candidates) {
        if (a.MergeCRM__c != a.CrmCode__c) {
          wantedPrimaryCrmCodes.add(a.MergeCRM__c);
          sourceCandidates.add(a);
        }
      }

      // 「マージ先確定済み」プライマリ群: MergeCRM__c = 自身のCrmCode__c
      Set<String> confirmedPrimaryCrmCodes = new Set<String>();
      if (!wantedPrimaryCrmCodes.isEmpty()) {
        for (Account pa : [
          SELECT CrmCode__c, MergeCRM__c
          FROM Account
          WHERE CrmCode__c IN :wantedPrimaryCrmCodes
        ]) {
          if (pa.MergeCRM__c == pa.CrmCode__c) {
            confirmedPrimaryCrmCodes.add(pa.CrmCode__c);
          } else {
            System.debug(
              'Primary未確定（MergeCRM≠CrmCode）でスキップ: ' +
                pa.CrmCode__c +
                ' / MergeCRM=' +
                pa.MergeCRM__c
            );
          }
        }
      }

      // 確定済みプライマリを持つソースだけStep1の対象にする
      Set<Id> sourceAccountIds = new Set<Id>();
      for (Account a : sourceCandidates) {
        if (confirmedPrimaryCrmCodes.contains(a.MergeCRM__c)) {
          sourceAccountIds.add(a.Id);
        }
      }

      if (!sourceAccountIds.isEmpty()) {
        System.debug(
          '=== 対象取引先 ' + sourceAccountIds.size() + ' 件 → Step1 起動 ==='
        );
        safelyExecuteBatch(
          new ChatterMigrationStep1Batch(sourceAccountIds),
          200
        );
        return; // 次回再スケジュールは finally で実行される
      }

      // === (iii) 対象なし → 何もしない（finally で次回再スケジュール） ===
      System.debug('=== 対象なし → 次の分に再実行 ===');
    } finally {
      // 本体の成否に関わらず必ず次回（1分後）を再スケジュールする。
      // 早期return・例外発生のいずれの経路でもここを通るため連鎖が途切れない。
      scheduleNext();
    }
  }

  /**
   * セルフヒーリング起動時に対象Account ID群を取得する。
   * 既存Logから一意なSourceAccountIdを最大1000件まで集める。
   */
  private static Set<Id> collectSourceAccountIds(
    List<ChatterMigrationLog__c> sampleLogs
  ) {
    // sampleLogs は LIMIT 1 で1件のみだが、SourceAccountId は別のLogでも共通の可能性があるので
    // 改めて未完了Logの全SourceAccountを集める
    Set<Id> ids = new Set<Id>();
    for (ChatterMigrationLog__c log : [
      SELECT SourceAccount__c
      FROM ChatterMigrationLog__c
      WHERE
        ((Step1Complete__c = TRUE
        AND Step2Complete__c = FALSE)
        OR (Step2Complete__c = TRUE
        AND Step3Complete__c = FALSE))
        AND RolledBack__c = FALSE
      LIMIT 1000
    ]) {
      if (log.SourceAccount__c != null) {
        ids.add((Id) log.SourceAccount__c);
      }
    }
    return ids;
  }

  /**
   * Database.executeBatch の安全ラッパー。
   * Flex Queue 上限などで失敗してもSchedulerが次サイクルで拾えるよう例外を握りつぶす。
   */
  private static void safelyExecuteBatch(
    Database.Batchable<SObject> job,
    Integer scope
  ) {
    try {
      Database.executeBatch(job, scope);
    } catch (Exception e) {
      System.debug(
        'Database.executeBatch 失敗: ' +
          e.getMessage() +
          ' → 次回 Scheduler 実行時にセルフヒーリングで再試行'
      );
    }
  }

  /**
   * 1分後に自身を再スケジュールする（チェーン方式）。
   * 既存の同名・類似名ジョブを必ず削除してから登録し、重複を物理的に防止する。
   *
   * 【Cron式の設計】buildCronExpression は 秒・分 を「1分後」の値で固定しつつ、
   * 時・日・月・年を * にした「繰り返し式」を生成する。
   * - 通常時: execute() が毎回これを呼び、毎分1分先へ進める（実質1分間隔）。
   * - 異常時: 再スケジュールに失敗しても、直前に登録済みの繰り返しジョブが
   *           時・日・月＝＊のため最大1時間後に同じ分で自動再発火して連鎖を復旧する。
   *   ※ Salesforce は分に * 等を使う1時間未満の繰り返しは不可（秒・分は整数必須）。
   *      そのため「1分チェーン＋時間粒度の繰り返し保険」という構成にしている。
   */
  public static void scheduleNext() {
    cleanupExistingJobs();

    Datetime nextRun = Datetime.now().addMinutes(1);
    String cronExp = buildCronExpression(nextRun);

    try {
      System.schedule(JOB_NAME, cronExp, new ChatterMigrationScheduler());
      System.debug(
        '=== 次回スケジュール登録: ' + JOB_NAME + ' (' + cronExp + ') ==='
      );
    } catch (Exception e) {
      // 同名ジョブが残っていた等のレースコンディション対策
      System.debug(
        'System.schedule 失敗: ' +
          e.getMessage() +
          ' → 再クリーンアップ後リトライ'
      );
      cleanupExistingJobs();
      try {
        System.schedule(JOB_NAME, cronExp, new ChatterMigrationScheduler());
      } catch (Exception e2) {
        System.debug('System.schedule リトライも失敗: ' + e2.getMessage());
      }
    }
  }

  /**
   * 既存の ChatterMigration 系スケジュールジョブを削除する。
   * - 新ジョブ名 JOB_NAME（固定）
   * - 旧ジョブ名（LEGACY_JOB_PREFIX で始まるDatetime入りジョブ名）
   * のいずれも対象に含める。
   *
   * 【重要】State フィルタを外し、DELETED 状態の残骸も含めて abort する。
   * System.schedule の名前一意制約は DELETED 状態の CronTrigger でもブロックされる挙動が
   * 確認されているため、全状態を対象にする必要がある。
   */
  /**
   * 【R2で追加】移行チェーン自身のスケジュールジョブかどうかを判定する。
   *
   * 掃除の対象は「現ジョブ名」と「旧ジョブ名（LEGACY_JOB_PREFIX 始まり）」だけである。
   *
   * 【なぜ Apex 側で判定するか】
   * SOQL の `LIKE 'ChatterMigration%'` は R2 で新設した日次の再集計バッチ
   * `ChatterMigrationRecalcBatch` にも一致する。さらに SOQL の LIKE では
   * `_` が**単一文字のワイルドカード**として扱われるため、
   * `LIKE 'ChatterMigration_%'` に変えても `ChatterMigrationRecalcBatch` に
   * 一致してしまう（`_` が `R` にマッチする）。
   * したがって厳密な判定は Apex の startsWith で行うしかない。
   *
   * 【これを怠るとどうなるか】
   * scheduleNext() は毎分呼ばれるので、**日次バッチの予約が1分以内に消える。**
   * dev ではチェーンが動いていないため気づけず、本番でのみ発現する
   * （2026-08-28 にコードレビューで検出）。
   */
  @TestVisible
  private static Boolean isChainJob(String jobName) {
    if (String.isBlank(jobName)) {
      return false;
    }
    // 日次の再集計バッチは別系統。名前で明示的に除外しておく
    if (jobName == ChatterMigrationRecalcBatch.JOB_NAME) {
      return false;
    }
    // R3: ロールバックの待機ジョブも別系統。
    // 現在の名前は ChatterMigration_ で始まらないので startsWith には掛からないが、
    // 名前を変えたときに毎分 abort される事故を防ぐため明示的に除外しておく。
    if (jobName == ChatterMigrationRollbackWaiter.JOB_NAME) {
      return false;
    }
    return jobName == JOB_NAME || jobName.startsWith(LEGACY_JOB_PREFIX);
  }

  private static void cleanupExistingJobs() {
    List<CronTrigger> existingJobs = [
      SELECT Id, CronJobDetail.Name, State
      FROM CronTrigger
      WHERE CronJobDetail.Name LIKE 'ChatterMigration%'
    ];
    for (CronTrigger ct : existingJobs) {
      // 【R2で追加】移行チェーン自身のジョブ以外は絶対に落とさない。
      // ここを素通りさせると、毎分の scheduleNext() のたびに
      // 日次の再集計バッチ（ChatterMigrationRecalcBatch）を abort してしまう。
      if (!isChainJob(ct.CronJobDetail.Name)) {
        System.debug(
          '掃除対象外（移行チェーン以外のジョブ）: ' + ct.CronJobDetail.Name
        );
        continue;
      }
      try {
        System.abortJob(ct.Id);
        System.debug(
          'aborted: ' + ct.CronJobDetail.Name + ' (' + ct.State + ')'
        );
      } catch (Exception e) {
        System.debug(
          'abortJob 失敗: ' +
            ct.CronJobDetail.Name +
            ' (' +
            ct.State +
            ') - ' +
            e.getMessage()
        );
      }
    }
  }

  /**
   * Datetime から System.schedule 用の Cron 式を生成する。
   * 秒・分は引数の値で固定し、時・日・月・年は * （ワイルドカード）にする。
   * これにより「1分後に1回」進めつつ、再スケジュールが失敗しても
   * 最大1時間後に同じ分で自動再発火する繰り返し式となる。
   * 形式: 秒 分 * * * ?
   */
  private static String buildCronExpression(Datetime dt) {
    return '' +
      dt.second() +
      ' ' +
      dt.minute() +
      ' ' +
      '* ' + // 時: 毎時
      '* ' + // 日: 毎日
      '* ' + // 月: 毎月
      '?'; // 曜日: 指定なし（日が * のため）
  }

  /**
   * 初回起動用の静的メソッド。
   * 管理者が開発者コンソールから1回だけ実行する。
   * 既存ジョブをすべて掃除してから、約10秒後に初回起動する。
   * 以降は execute() が finally で毎分チェーンを継続する。
   */
  public static void startNow() {
    cleanupExistingJobs();
    Datetime nextRun = Datetime.now().addSeconds(10);
    String cronExp = buildCronExpression(nextRun);
    try {
      System.schedule(JOB_NAME, cronExp, new ChatterMigrationScheduler());
      System.debug(
        '=== 初回スケジュール登録完了: ' + JOB_NAME + ' (' + cronExp + ') ==='
      );
    } catch (Exception e) {
      System.debug('初回スケジュール登録失敗: ' + e.getMessage());
    }
  }

  /**
   * 全停止用の静的メソッド。
   * 管理者が「移行を一旦止めたい」場合に開発者コンソールから実行する。
   */
  public static void stopAll() {
    cleanupExistingJobs();
    System.debug('=== ChatterMigration スケジュールジョブを全停止しました ===');
  }
}
