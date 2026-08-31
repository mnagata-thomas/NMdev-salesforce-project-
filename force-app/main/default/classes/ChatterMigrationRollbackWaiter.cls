/**
 * ChatterMigrationRollbackWaiter
 *
 * ChatterMigrationRollbackBatch を「実行中の移行チェーンが空くまで待ってから」起動する。
 *
 * 【なぜ待つ必要があるか】
 *  Account.ChatterRollbackInProgress__c は「これから拾われる」経路を止めるが、
 *  フラグを立てた瞬間に既に走っているバッチは止まらない。
 *  巻き戻しと移行が同時に走ると、まだ RolledBack__c = false のログを移行側が拾って
 *  再移行してしまう。そこでフラグを立てた直後は実処理に入らず、実行中の移行バッチが
 *  無くなるまで待つ（差分仕様書 5.3(4)）。
 *
 * 【ChatterMigrationScheduler を停止しない】
 *  停止忘れによる再開漏れを避けるため、運用手順に停止を入れない設計にしている。
 *  代わりに次の2段で競合を防ぐ。
 *   ① ChatterRollbackInProgress__c によるレコード単位の除外
 *   ② Scheduler の二重起動ガード。待機ジョブが CronTrigger に居る間は
 *      Scheduler は他の取引先のチェーンも新規に起動しない
 *
 * 【待機ジョブは CronTrigger にしか居ない】
 *  System.schedule しただけの Schedulable は AsyncApexJob に存在しない。
 *  発火して初めて AsyncApexJob（JobType = 'ScheduledApex'）になる。
 *  そのため Scheduler 側のガードは CronTrigger を見る（差分仕様書 5.3(3)）。
 *
 * 【流れ】
 *  1. requestForLog(logId)
 *       → 起動条件を検証し、移行元・移行先に ChatterRollbackInProgress__c = true を立て、
 *         自分を1分後に登録する
 *  2. execute()
 *       → 実行中の移行バッチが0件なら ChatterMigrationRollbackBatch.forLog(logId) を起動
 *       → 0件でなければ1分後に自分を再登録（MAX_ATTEMPTS 回まで）
 *  3. RollbackBatch.finish がフラグを false に戻す → Scheduler が通常運転に復帰
 *
 * 【上限に達したら】
 *  フラグを false に戻し、ChatterMigrationNotifier（R1）で通知する。
 *  システムをブロックしたまま放置しない。
 */
public without sharing class ChatterMigrationRollbackWaiter implements Schedulable {
  /**
   * 待機ジョブ名。**固定文字列にする。**
   * System.schedule の名前一意制約で二重登録を防ぎ、Scheduler のガードからも
   * この名前で検知する。ChatterMigration_ で始まらない名前なので、
   * Scheduler の cleanupExistingJobs() の掃除対象にはならない。
   */
  public static final String JOB_NAME = 'ChatterMigrationRollbackWait';

  /** 再登録の上限。1分間隔なので実質60分。 */
  public static final Integer MAX_ATTEMPTS = 60;

  /** 通知メールのフェーズ名 */
  private static final String PHASE = 'ロールバックの待機';

  /** 待つ対象のバッチ。RollbackBatch も含める（理由は countActiveBatches のコメント）。 */
  private static final Set<String> BLOCKING_CLASS_NAMES = new Set<String>{
    'ChatterMigrationStep1Batch',
    'ChatterMigrationStep1_5Batch',
    'ChatterMigrationStep2Batch',
    'ChatterMigrationStep3Batch',
    'ChatterMigrationRollbackBatch'
  };

  private Id logId;
  private Integer attempt;

  // テストから結果を確認するための記録
  @TestVisible
  private static Boolean lastLaunched = false;
  @TestVisible
  private static Boolean lastGaveUp = false;
  @TestVisible
  private static Integer lastAttempt = 0;
  @TestVisible
  private static Integer lastActiveBatches = 0;

  /**
   * テスト専用: 実行中バッチ件数の差し替え。
   * テストクラスでは実行中の BatchApex を作れないため、待機・打ち切りの分岐を
   * 検証するにはここを差し替えるしかない。
   * **Test.isRunningTest() で守っているので本番の挙動には影響しない。**
   */
  @TestVisible
  private static Integer activeBatchOverrideForTest = null;

  // ------------------------------------------------------------------
  // 入口
  // ------------------------------------------------------------------

  public ChatterMigrationRollbackWaiter(Id logId) {
    this(logId, 1);
  }

  @TestVisible
  private ChatterMigrationRollbackWaiter(Id logId, Integer attempt) {
    this.logId = logId;
    this.attempt = (attempt == null || attempt < 1) ? 1 : attempt;
  }

  /**
   * 【LWC / 匿名Apex からの入口】ログ1件を起点にロールバックを要求する。
   *
   * 起動できない理由（ログが無い・移行元が未設定）はここで例外になる。
   * 待ってから失敗させるのではなく、要求した時点で利用者に理由を返す。
   *
   * @return 登録した待機ジョブの CronTrigger Id
   */
  public static Id requestForLog(Id logId) {
    // 起動条件の検証。満たさない場合は理由付きの例外が飛ぶ。
    ChatterMigrationRollbackBatch.forLog(logId);

    Set<Id> affected = ChatterMigrationRollbackBatch.resolveAffectedAccountIdsForLog(
      logId
    );
    if (affected.isEmpty()) {
      throw new ChatterMigrationRollbackBatch.ChatterMigrationRollbackException(
        '対象取引先が解決できませんでした。ログId=' + logId
      );
    }

    // 先にフラグを立ててから待機ジョブを登録する。
    // 順序が逆だと、待機ジョブが即発火した場合にフラグ未設定のまま巻き戻しが走る。
    ChatterMigrationRollbackBatch.setRollbackInProgress(affected, true);

    return scheduleSelf(logId, 1);
  }

  // ------------------------------------------------------------------
  // Schedulable
  // ------------------------------------------------------------------

  public void execute(SchedulableContext sc) {
    lastLaunched = false;
    lastGaveUp = false;
    lastAttempt = this.attempt;

    // 自分の CronTrigger を掃除する。
    // System.schedule の名前一意制約は DELETED 状態の CronTrigger でもブロックされるため、
    // 再登録の前に必ず落とす（ChatterMigrationScheduler と同じ扱い）。
    abortExistingJobs();

    Integer active = countActiveBatches();
    lastActiveBatches = active;

    if (active == 0) {
      try {
        Id jobId = Database.executeBatch(
          ChatterMigrationRollbackBatch.forLog(this.logId),
          ChatterMigrationRollbackBatch.DEFAULT_SCOPE
        );
        lastLaunched = true;
        System.debug(
          '=== ロールバックを起動: logId=' +
            this.logId +
            ' jobId=' +
            jobId +
            ' (待機 ' +
            this.attempt +
            ' 回目) ==='
        );
      } catch (Exception e) {
        // 起動そのものに失敗した場合は待ち続けても直らない。
        // フラグを戻して通知する。
        giveUp('ロールバックの起動に失敗しました: ' + e.getMessage());
      }
      return;
    }

    if (this.attempt >= MAX_ATTEMPTS) {
      giveUp(
        '実行中の移行バッチが ' +
          MAX_ATTEMPTS +
          ' 分待っても空かなかったため、ロールバックの待機を打ち切りました。' +
          '実行中バッチ ' +
          active +
          ' 件。移行チェーンが詰まっている可能性があります。'
      );
      return;
    }

    System.debug(
      '実行中の移行バッチ ' +
        active +
        ' 件 → 1分後に再確認（' +
        this.attempt +
        '/' +
        MAX_ATTEMPTS +
        '）'
    );
    scheduleSelf(this.logId, this.attempt + 1);
  }

  // ------------------------------------------------------------------
  // 内部処理
  // ------------------------------------------------------------------

  /**
   * 実行中の移行・巻き戻しバッチの件数を返す。
   *
   * 【BatchApexWorker を見ない理由】
   *  親（BatchApex）と1対1で並ぶことを実測済み。親だけ見れば足りる。
   *
   * 【ChatterMigrationRollbackBatch も待つ理由（仕様書からの意図的な差異）】
   *  差分仕様書 5.3(4) は待機対象を Step1/1.5/2/3 の4クラスとしているが、
   *  実装では RollbackBatch も含めた。別のロールバックが走っている最中に
   *  2本目を起動すると、同じログに対して復元と削除が交差しうるため。
   *  Scheduler の二重起動ガードも同じ5クラスを見ており、条件を揃えている。
   */
  private Integer countActiveBatches() {
    if (Test.isRunningTest() && activeBatchOverrideForTest != null) {
      return activeBatchOverrideForTest;
    }
    return [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        JobType = 'BatchApex'
        AND Status IN ('Queued', 'Preparing', 'Processing', 'Holding')
        AND ApexClass.Name IN :BLOCKING_CLASS_NAMES
    ];
  }

  /**
   * 待機を打ち切る。フラグを戻し、通知する。
   * **フラグを戻さずに打ち切ってはいけない。**その取引先が静かに移行対象外のまま残る。
   */
  private void giveUp(String reason) {
    lastGaveUp = true;
    System.debug('=== ロールバックの待機を打ち切り: ' + reason + ' ===');

    Id sourceAccountId = null;
    try {
      Set<Id> affected = ChatterMigrationRollbackBatch.resolveAffectedAccountIdsForLog(
        this.logId
      );
      ChatterMigrationRollbackBatch.setRollbackInProgress(affected, false);
      for (ChatterMigrationLog__c log : [
        SELECT SourceAccount__c
        FROM ChatterMigrationLog__c
        WHERE Id = :this.logId
        LIMIT 1
      ]) {
        sourceAccountId = log.SourceAccount__c;
      }
    } catch (Exception e) {
      System.debug(
        'ChatterRollbackInProgress__c の解除に失敗: ' + e.getMessage()
      );
    }

    try {
      ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();
      errors.record(reason, sourceAccountId);
      ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
    } catch (Exception e) {
      System.debug('待機打ち切りの通知に失敗: ' + e.getMessage());
    }
  }

  /**
   * 自分を1分後に登録する。
   *
   * 【Cron式の設計】ChatterMigrationScheduler.buildCronExpression と同じ形にしている。
   * 秒・分は「1分後」の値で固定し、時・日・月は * にする。
   * 再登録に失敗しても、直前に登録済みのジョブが時・日・月＝＊のため
   * 最大1時間後に同じ分で自動再発火して待機を復旧する。
   * **どちらか一方を変えるときは両方を揃える。**
   */
  private static Id scheduleSelf(Id logId, Integer attempt) {
    Datetime nextRun = Datetime.now().addMinutes(1);
    String cronExp =
      '' +
      nextRun.second() +
      ' ' +
      nextRun.minute() +
      ' ' +
      '* ' + // 時: 毎時
      '* ' + // 日: 毎日
      '* ' + // 月: 毎月
      '?'; // 曜日: 指定なし（日が * のため）

    try {
      return System.schedule(
        JOB_NAME,
        cronExp,
        new ChatterMigrationRollbackWaiter(logId, attempt)
      );
    } catch (Exception e) {
      // 同名ジョブが残っていた等のレースコンディション対策
      System.debug(
        '待機ジョブの登録に失敗: ' +
          e.getMessage() +
          ' → 再クリーンアップ後リトライ'
      );
      abortExistingJobs();
      try {
        return System.schedule(
          JOB_NAME,
          cronExp,
          new ChatterMigrationRollbackWaiter(logId, attempt)
        );
      } catch (Exception e2) {
        System.debug('待機ジョブの登録リトライも失敗: ' + e2.getMessage());
        return null;
      }
    }
  }

  /**
   * 待機ジョブの CronTrigger を全状態（DELETED 含む）落とす。
   * 名前が固定なので、掃除対象を名前の完全一致で限定できる。
   */
  @TestVisible
  private static void abortExistingJobs() {
    for (CronTrigger ct : [
      SELECT Id, State
      FROM CronTrigger
      WHERE CronJobDetail.Name = :JOB_NAME
    ]) {
      try {
        System.abortJob(ct.Id);
        System.debug('aborted: ' + JOB_NAME + ' (' + ct.State + ')');
      } catch (Exception e) {
        System.debug(
          '待機ジョブの abort に失敗: ' + ct.Id + ' / ' + e.getMessage()
        );
      }
    }
  }

  /**
   * 待機ジョブが登録されているかを返す。Scheduler のガードと LWC の表示で使う。
   * **State != 'DELETED' で絞る。**abortJob 後の残骸を「待機中」と誤認しないため。
   */
  public static Boolean isPending() {
    return [
        SELECT COUNT()
        FROM CronTrigger
        WHERE CronJobDetail.Name = :JOB_NAME AND State != 'DELETED'
      ] > 0;
  }

  /**
   * 待機を手動で取り消す。
   *
   * **ジョブを落とすだけでは足りない。**ChatterRollbackInProgress__c を戻さないと
   * その取引先が静かに移行対象外のまま残る（日次バッチの掃除まで気づけない）。
   * そのため対象ログを受け取ってフラグまで戻す。
   */
  public static void cancelForLog(Id logId) {
    abortExistingJobs();
    if (logId == null) {
      return;
    }
    Set<Id> affected = ChatterMigrationRollbackBatch.resolveAffectedAccountIdsForLog(
      logId
    );
    ChatterMigrationRollbackBatch.setRollbackInProgress(affected, false);
    System.debug('待機を手動で取り消し: logId=' + logId);
  }
}
