/**
 * ChatterMigrationScheduler
 *
 * 定期実行スケジューラ。
 * MergeCRM__c が設定済み かつ CrmCode__c と異なる かつ
 * ChatterMigrated__c = false の取引先を検出し、
 * Step1Batchを起動する。
 * 対象がない場合も1分後に自身を再スケジュールして待機する。
 * 常に1ジョブのみ動作するよう、既存ジョブを削除してから再登録する。
 */
public class ChatterMigrationScheduler implements Schedulable {

    // ジョブ名のプレフィックス（既存ジョブ検索用）
    public static final String JOB_PREFIX = 'ChatterMigration_';

    /**
     * execute: スケジュール実行時に呼ばれるメインメソッド
     */
    public void execute(SchedulableContext sc) {

        // === 対象取引先を検出 ===
        // MergeCRM__c != null かつ MergeCRM__c != CrmCode__c かつ 未移行
        List<Account> targets = [
            SELECT Id, CrmCode__c, MergeCRM__c
            FROM Account
            WHERE MergeCRM__c != null
              AND ChatterMigrated__c = false
            LIMIT 1000
        ];

        // MergeCRM__c != CrmCode__c のもののみ抽出
        Set<Id> sourceAccountIds = new Set<Id>();
        for (Account a : targets) {
            if (a.MergeCRM__c != a.CrmCode__c) {
                sourceAccountIds.add(a.Id);
            }
        }

        if (!sourceAccountIds.isEmpty()) {
            // === 対象あり → Step1Batch起動 ===
            System.debug('=== 対象取引先 ' + sourceAccountIds.size() + ' 件 → Step1 起動 ===');
            Database.executeBatch(new ChatterMigrationStep1Batch(sourceAccountIds), 200);
        } else {
            // === 対象なし → 1分後に再スケジュールして待機 ===
            System.debug('=== 対象なし → 1分後に再スケジュール ===');
            scheduleNext();
        }
    }

    /**
     * 1分後に自身を再スケジュールする。
     * 既存の同名ジョブを削除してから登録し、重複を防止する。
     */
    public static void scheduleNext() {
        // 既存ジョブを削除（重複防止）
        cleanupExistingJobs();

        // 1分後のCron式を生成
        Datetime nextRun = Datetime.now().addMinutes(1);
        String cronExp = ''
            + nextRun.second() + ' '
            + nextRun.minute() + ' '
            + nextRun.hour() + ' '
            + nextRun.day() + ' '
            + nextRun.month() + ' '
            + '? '
            + nextRun.year();

        String jobName = JOB_PREFIX + Datetime.now().getTime();
        System.schedule(jobName, cronExp, new ChatterMigrationScheduler());
        System.debug('=== 次回スケジュール登録: ' + jobName + ' ===');
    }

    /**
     * 既存のChatterMigrationジョブを削除する。
     * 常に1ジョブのみ存在するようにする。
     */
    private static void cleanupExistingJobs() {
        List<CronTrigger> existingJobs = [
            SELECT Id
            FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'ChatterMigration_%'
              AND State IN ('WAITING', 'ACQUIRED')
        ];
        for (CronTrigger ct : existingJobs) {
            System.abortJob(ct.Id);
        }
    }

    /**
     * 初回起動用の静的メソッド。
     * 管理者が開発者コンソールから1回だけ実行する。
     */
    public static void startNow() {
        cleanupExistingJobs();
        Datetime nextRun = Datetime.now().addSeconds(10);
        String cronExp = ''
            + nextRun.second() + ' '
            + nextRun.minute() + ' '
            + nextRun.hour() + ' '
            + nextRun.day() + ' '
            + nextRun.month() + ' '
            + '? '
            + nextRun.year();

        String jobName = JOB_PREFIX + Datetime.now().getTime();
        System.schedule(jobName, cronExp, new ChatterMigrationScheduler());
        System.debug('=== 初回スケジュール登録完了 ===');
    }
}