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
     * 優先順位: (i) Step2/3 のセルフヒーリング → (ii) 新規Step1起動 → (iii) 待機
     */
    public void execute(SchedulableContext sc) {

        // === (i) セルフヒーリング: 中途半端なLogがあれば続きを起動 ===
        // Step1完了/Step2未完了 のログがあれば Step2 を起動
        List<ChatterMigrationLog__c> step2Pending = [
            SELECT Id, SourceAccount__c
            FROM ChatterMigrationLog__c
            WHERE Step1Complete__c = true
              AND Step2Complete__c = false
              AND RolledBack__c = false
            LIMIT 1
        ];
        if (!step2Pending.isEmpty()) {
            Set<Id> sourceIds = collectSourceAccountIds(step2Pending);
            System.debug('=== セルフヒーリング: Step2 起動（対象Account ' + sourceIds.size() + ' 件） ===');
            safelyExecuteBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
            scheduleNext();
            return;
        }

        // Step2完了/Step3未完了 のログがあれば Step3 を起動
        List<ChatterMigrationLog__c> step3Pending = [
            SELECT Id, SourceAccount__c
            FROM ChatterMigrationLog__c
            WHERE Step2Complete__c = true
              AND Step3Complete__c = false
              AND RolledBack__c = false
            LIMIT 1
        ];
        if (!step3Pending.isEmpty()) {
            Set<Id> sourceIds = collectSourceAccountIds(step3Pending);
            System.debug('=== セルフヒーリング: Step3 起動（対象Account ' + sourceIds.size() + ' 件） ===');
            safelyExecuteBatch(new ChatterMigrationStep3Batch(sourceIds), 200);
            scheduleNext();
            return;
        }

        // === (ii) 新規対象検出 → Step1 起動 ===
        List<Account> targets = [
            SELECT Id, CrmCode__c, MergeCRM__c
            FROM Account
            WHERE MergeCRM__c != null
              AND ChatterMigrated__c = false
            LIMIT 1000
        ];

        Set<Id> sourceAccountIds = new Set<Id>();
        for (Account a : targets) {
            if (a.MergeCRM__c != a.CrmCode__c) {
                sourceAccountIds.add(a.Id);
            }
        }

        if (!sourceAccountIds.isEmpty()) {
            System.debug('=== 対象取引先 ' + sourceAccountIds.size() + ' 件 → Step1 起動 ===');
            safelyExecuteBatch(new ChatterMigrationStep1Batch(sourceAccountIds), 200);
            scheduleNext();
            return;
        }

        // === (iii) 対象なし → 1分後に再スケジュール ===
        System.debug('=== 対象なし → 1分後に再スケジュール ===');
        scheduleNext();
    }

    /**
     * セルフヒーリング起動時に対象Account ID群を取得する。
     * 既存Logから一意なSourceAccountIdを最大1000件まで集める。
     */
    private static Set<Id> collectSourceAccountIds(List<ChatterMigrationLog__c> sampleLogs) {
        // sampleLogs は LIMIT 1 で1件のみだが、SourceAccountId は別のLogでも共通の可能性があるので
        // 改めて未完了Logの全SourceAccountを集める
        Set<Id> ids = new Set<Id>();
        for (ChatterMigrationLog__c log : [
            SELECT SourceAccount__c
            FROM ChatterMigrationLog__c
            WHERE (
                (Step1Complete__c = true AND Step2Complete__c = false)
                OR (Step2Complete__c = true AND Step3Complete__c = false)
            )
              AND RolledBack__c = false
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
    private static void safelyExecuteBatch(Database.Batchable<SObject> job, Integer scope) {
        try {
            Database.executeBatch(job, scope);
        } catch (Exception e) {
            System.debug('Database.executeBatch 失敗: ' + e.getMessage()
                + ' → 次回 Scheduler 実行時にセルフヒーリングで再試行');
        }
    }

    /**
     * 1分後に自身を再スケジュールする。
     * 既存の同名・類似名ジョブを必ず削除してから登録し、重複を物理的に防止する。
     */
    public static void scheduleNext() {
        cleanupExistingJobs();

        Datetime nextRun = Datetime.now().addMinutes(1);
        String cronExp = buildCronExpression(nextRun);

        try {
            System.schedule(JOB_NAME, cronExp, new ChatterMigrationScheduler());
            System.debug('=== 次回スケジュール登録: ' + JOB_NAME + ' @ ' + nextRun + ' ===');
        } catch (Exception e) {
            // 同名ジョブが残っていた等のレースコンディション対策
            System.debug('System.schedule 失敗: ' + e.getMessage() + ' → 再クリーンアップ後リトライ');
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
     */
    private static void cleanupExistingJobs() {
        List<CronTrigger> existingJobs = [
            SELECT Id, CronJobDetail.Name
            FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'ChatterMigration%'
              AND State IN ('WAITING', 'ACQUIRED')
        ];
        for (CronTrigger ct : existingJobs) {
            try {
                System.abortJob(ct.Id);
            } catch (Exception e) {
                System.debug('abortJob 失敗: ' + ct.CronJobDetail.Name
                    + ' - ' + e.getMessage());
            }
        }
    }

    /**
     * Datetime から System.schedule 用の Cron 式を生成する。
     */
    private static String buildCronExpression(Datetime dt) {
        return ''
            + dt.second() + ' '
            + dt.minute() + ' '
            + dt.hour() + ' '
            + dt.day() + ' '
            + dt.month() + ' '
            + '? '
            + dt.year();
    }

    /**
     * 初回起動用の静的メソッド。
     * 管理者が開発者コンソールから1回だけ実行する。
     * 既存ジョブをすべて掃除してから10秒後に初回起動。
     */
    public static void startNow() {
        cleanupExistingJobs();
        Datetime nextRun = Datetime.now().addSeconds(10);
        String cronExp = buildCronExpression(nextRun);
        try {
            System.schedule(JOB_NAME, cronExp, new ChatterMigrationScheduler());
            System.debug('=== 初回スケジュール登録完了: ' + JOB_NAME + ' ===');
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

    /**
     * 【互換性のためのstub・将来削除予定】
     * 過去バージョンのStep3Batchが scheduleNextSafe() を呼んでいた場合に
     * デプロイ時のメタデータ整合性エラーを回避するために用意。
     * 新コードの完全デプロイ完了後に削除すること。
     */
    @Deprecated
    public static void scheduleNextSafe() {
        scheduleNext();
    }
}
