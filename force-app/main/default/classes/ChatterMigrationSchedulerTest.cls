/**
 * ChatterMigrationSchedulerTest
 *
 * Schedulerのセルフヒーリング機能・ジョブ重複防止・全停止の動作を検証する。
 *
 * 【テスト方針】
 * - Test.startTest()/stopTest() 内で Schedulable.execute を直接呼ぶ。
 * - Schedulerが Database.executeBatch を呼んだことは AsyncApexJob を見て検証する。
 * - System.schedule 呼び出しは Test 環境でも CronTrigger に登録されるので、
 *   登録/重複防止/全停止が確認できる。
 */
@isTest
private class ChatterMigrationSchedulerTest {
  /**
   * セルフヒーリング: Step1完了/Step2未完了のLogがある状態で Scheduler を呼ぶと、
   * Step2Batch が起動されること。
   */
  @isTest
  static void testSelfHealingTriggersStep2() {
    // === セットアップ: Step1完了/Step2未完了のLog ===
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // プライマリAは自分自身を指す MergeCRM__c をセット (= マージ先確定)
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    FeedItem oldFi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Old',
      Type = 'TextPost'
    );
    insert oldFi;
    FeedItem newFi = new FeedItem(
      ParentId = accA.Id,
      Body = 'Old',
      Type = 'TextPost'
    );
    insert newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = false, // ← Step2未完了
      Step3Complete__c = false,
      RolledBack__c = false
    );

    // === 実行 ===
    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    // === 検証: Step2Batch が起動されたこと ===
    List<AsyncApexJob> jobs = [
      SELECT Id, ApexClass.Name, Status
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep2Batch'
        AND JobType = 'BatchApex'
    ];
    System.assert(
      jobs.size() > 0,
      'Step1完了/Step2未完了Logがあれば Step2Batch が起動されるべき'
    );
  }

  /**
   * セルフヒーリング: Step2完了/Step3未完了のLogがある状態で Scheduler を呼ぶと、
   * Step3Batch が起動されること。
   */
  @isTest
  static void testSelfHealingTriggersStep3() {
    // === セットアップ ===
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // プライマリAは自分自身を指す MergeCRM__c をセット (= マージ先確定)
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    FeedItem oldFi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Old',
      Type = 'TextPost'
    );
    insert oldFi;
    FeedItem newFi = new FeedItem(
      ParentId = accA.Id,
      Body = 'Old',
      Type = 'TextPost'
    );
    insert newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = true, // ← Step2完了
      Step3Complete__c = false, // ← Step3未完了
      RolledBack__c = false
    );

    // === 実行 ===
    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    // === 検証: Step3Batch が起動されたこと ===
    List<AsyncApexJob> jobs = [
      SELECT Id, ApexClass.Name
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep3Batch'
        AND JobType = 'BatchApex'
    ];
    System.assert(
      jobs.size() > 0,
      'Step2完了/Step3未完了Logがあれば Step3Batch が起動されるべき'
    );
  }

  /**
   * 新規対象検出: 未完了Logが無く、未移行Accountだけがあれば Step1Batch が起動される。
   */
  @isTest
  static void testNewTargetTriggersStep1() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // プライマリAは自分自身を指す MergeCRM__c をセット (= マージ先確定)
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    FeedItem fi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Test',
      Type = 'TextPost'
    );
    insert fi;

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    List<AsyncApexJob> jobs = [
      SELECT Id, ApexClass.Name
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
    System.assert(
      jobs.size() > 0,
      '未移行Accountがあれば Step1Batch が起動されるべき'
    );
  }

  /**
   * 対象なし: 何も対象が無ければバッチは起動されない（Schedulerの再登録のみ）。
   */
  @isTest
  static void testNoTargetSkipsBatch() {
    // 何もセットアップしない（対象Account無し、Log無し）

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    List<AsyncApexJob> batchJobs = [
      SELECT Id
      FROM AsyncApexJob
      WHERE
        ApexClass.Name LIKE 'ChatterMigrationStep%'
        AND JobType = 'BatchApex'
    ];
    System.assertEquals(
      0,
      batchJobs.size(),
      '対象なしの場合バッチは起動されないべき'
    );
  }

  /**
   * ジョブ重複防止: scheduleNext を連続で呼んでも CronTrigger は常に1つだけ存在する。
   * （同名 ChatterMigration_Main の物理的一意制約を検証）
   */
  @isTest
  static void testScheduleNextPreventsDuplication() {
    Test.startTest();
    ChatterMigrationScheduler.scheduleNext();
    ChatterMigrationScheduler.scheduleNext();
    ChatterMigrationScheduler.scheduleNext();
    Test.stopTest();

    // 【R2で修正】LIKE 'ChatterMigration%' で数えると、組織に実在する
    // 日次の再集計バッチ（ChatterMigrationRecalcBatch）まで数えてしまい環境依存になる。
    // このテストが見たいのは「チェーン自身のジョブが重複しないこと」なので名前で厳密に絞る。
    List<CronTrigger> jobs = [
      SELECT Id, CronJobDetail.Name
      FROM CronTrigger
      WHERE
        CronJobDetail.Name = :ChatterMigrationScheduler.JOB_NAME
        AND State != 'DELETED'
    ];
    System.assertEquals(
      1,
      jobs.size(),
      'scheduleNext を複数回呼んでもチェーン自身のジョブは1つだけ'
    );
    System.assertEquals(
      ChatterMigrationScheduler.JOB_NAME,
      jobs[0].CronJobDetail.Name,
      'ジョブ名は JOB_NAME 定数で固定'
    );
  }

  /**
   * startNow / stopAll の動作確認。
   */
  @isTest
  static void testStartNowAndStopAll() {
    Test.startTest();
    ChatterMigrationScheduler.startNow();

    // 【R2で修正】チェーン自身のジョブ名で絞る（理由は上のテストのコメントと同じ）
    Integer afterStart = [
      SELECT COUNT()
      FROM CronTrigger
      WHERE
        CronJobDetail.Name = :ChatterMigrationScheduler.JOB_NAME
        AND State != 'DELETED'
    ];
    System.assertEquals(
      1,
      afterStart,
      'startNow 後にチェーンのジョブが1つ存在'
    );

    ChatterMigrationScheduler.stopAll();

    Integer afterStop = [
      SELECT COUNT()
      FROM CronTrigger
      WHERE
        CronJobDetail.Name = :ChatterMigrationScheduler.JOB_NAME
        AND State IN ('WAITING', 'ACQUIRED')
    ];
    Test.stopTest();

    System.assertEquals(0, afterStop, 'stopAll 後にジョブは全て削除');
  }

  /**
   * ChatterMigrated__c=true のAccountは Scheduler に拾われない（再ピック防止）。
   * 注: 双方向同意条件もクリアした上で ChatterMigrated__c=true による除外を確認する。
   */
  @isTest
  static void testCompletedAccountIsSkipped() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'Already Migrated',
      MergeCRM__c = accA.CrmCode__c,
      ChatterMigrated__c = true // ← 既に移行済み
    );
    insert accB;

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    List<AsyncApexJob> jobs = [
      SELECT Id
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
    System.assertEquals(
      0,
      jobs.size(),
      'ChatterMigrated__c=true のAccountは Step1 起動の対象にならない'
    );
  }

  /**
   * プライマリ未確定（MergeCRM__c が空）の場合は Step1 が起動されない。
   * 双方向同意の安全機構を検証する。
   */
  @isTest
  static void testUnconfirmedPrimaryIsSkipped() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // ★プライマリの MergeCRM__c をセットしない（未確定）

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    // FeedItem を作って Source 側を有効に
    FeedItem fi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Test',
      Type = 'TextPost'
    );
    insert fi;

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    List<AsyncApexJob> jobs = [
      SELECT Id
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
    System.assertEquals(
      0,
      jobs.size(),
      'プライマリ未確定なら Step1Batch は起動されないべき'
    );
  }

  /**
   * cleanupExistingJobs の網羅性確認:
   * 旧ジョブ名(LEGACY_JOB_PREFIX)を含む既存ジョブも掃除されること。
   * これにより scheduleNext は常に名前競合なく成功する。
   */
  @isTest
  static void testCleanupAlsoCatchesLegacyJobs() {
    // 旧名形式のジョブを登録（過去Schedulerが残した想定）
    Datetime future = Datetime.now().addMinutes(5);
    String cron =
      future.second() +
      ' ' +
      future.minute() +
      ' ' +
      future.hour() +
      ' ' +
      future.day() +
      ' ' +
      future.month() +
      ' ? ' +
      future.year();

    Test.startTest();
    // 旧名で1件、現名で1件を登録
    System.schedule(
      'ChatterMigration_Legacy123',
      cron,
      new ChatterMigrationScheduler()
    );

    // scheduleNext を呼ぶと両方掃除されて、現名で1つだけになるはず
    ChatterMigrationScheduler.scheduleNext();
    Test.stopTest();

    // 【R2で修正】旧名と現名だけを対象にする。
    // LIKE 'ChatterMigration%' だと日次の再集計バッチまで数えて環境依存になる。
    List<CronTrigger> remaining = [
      SELECT CronJobDetail.Name
      FROM CronTrigger
      WHERE
        CronJobDetail.Name IN (
          :ChatterMigrationScheduler.JOB_NAME,
          'ChatterMigration_Legacy123'
        )
        AND State != 'DELETED'
    ];
    System.assertEquals(1, remaining.size(), '旧名は abort され現名のみ残る');
    System.assertEquals(
      ChatterMigrationScheduler.JOB_NAME,
      remaining[0].CronJobDetail.Name,
      '残るのは固定名のみ'
    );
  }

  /**
   * 二重起動ガード: ChatterMigration系バッチが実行中の状態で execute を呼ぶと、
   * 新たなバッチは起動されない（重複起動の防止）。
   * 繰り返しCron(毎分)化に伴い、前回バッチ実行中の重複起動を防ぐためのガードを検証する。
   */
  @isTest
  static void testGuardSkipsWhenBatchAlreadyRunning() {
    // 本来なら Step1 が起動する条件を整える（双方向同意済み）
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    FeedItem fi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Test',
      Type = 'TextPost'
    );
    insert fi;

    Test.startTest();
    // 先に1本バッチを起動して「実行中(Queued/Holding)」状態を作る
    Database.executeBatch(
      new ChatterMigrationStep1Batch(new Set<Id>{ accB.Id }),
      200
    );
    // この状態で execute を呼ぶ → ガードでスキップされ、2本目は起動されないはず
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    // Step1Batch の AsyncApexJob は最初の1本だけ（execute由来の2本目が無い）
    Integer step1Count = [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
    System.assertEquals(
      1,
      step1Count,
      'バッチ実行中は execute がバッチを二重起動しないべき'
    );
  }

  /**
   * 【R2の回帰テスト】cleanupExistingJobs が「移行チェーン以外の ChatterMigration* ジョブ」を
   * 落とさないこと。
   *
   * 【背景】cleanupExistingJobs は SOQL の LIKE 'ChatterMigration%' で拾って abort していた。
   * R2 で新設した日次の再集計バッチ ChatterMigrationRecalcBatch もこれに一致するため、
   * **毎分呼ばれる scheduleNext() のたびに日次バッチの予約が消える**状態だった。
   * dev はチェーンが動いていないため発現せず、本番でのみ壊れる類のバグである
   * （2026-08-28 にコードレビューで検出）。
   *
   * ここでは実ジョブ名との衝突を避けるため、
   * 「ChatterMigration で始まるが ChatterMigration_ では始まらない」別名のジョブで検証する。
   * 実ジョブ名そのものの判定は testIsChainJobDiscriminatesDailyBatch で行う。
   */
  @isTest
  static void testCleanupKeepsNonChainChatterMigrationJobs() {
    Datetime future = Datetime.now().addHours(1);
    String cron =
      future.second() +
      ' ' +
      future.minute() +
      ' ' +
      future.hour() +
      ' ' +
      future.day() +
      ' ' +
      future.month() +
      ' ? ' +
      future.year();

    Test.startTest();
    String otherJobId = System.schedule(
      'ChatterMigrationRecalcTestOnly',
      cron,
      new ChatterMigrationRecalcBatch()
    );
    // 毎分の再登録を1回起こす
    ChatterMigrationScheduler.scheduleNext();
    Test.stopTest();

    List<CronTrigger> survived = [
      SELECT Id, State, CronJobDetail.Name
      FROM CronTrigger
      WHERE Id = :otherJobId AND State != 'DELETED'
    ];
    System.assertEquals(
      1,
      survived.size(),
      '移行チェーン以外の ChatterMigration* ジョブは scheduleNext で落としてはいけない'
    );

    List<CronTrigger> chain = [
      SELECT Id
      FROM CronTrigger
      WHERE
        CronJobDetail.Name = :ChatterMigrationScheduler.JOB_NAME
        AND State != 'DELETED'
    ];
    System.assertEquals(1, chain.size(), 'チェーン自身のジョブは1つだけ残る');
  }

  /**
   * 【R2の回帰テスト】isChainJob が実ジョブ名を正しく判別すること。
   * 上のテストは実ジョブ名との衝突を避けて別名で検証しているため、
   * 本当の名前（ChatterMigrationRecalcBatch）はここで直接判定する。
   */
  @isTest
  static void testIsChainJobDiscriminatesDailyBatch() {
    System.assertEquals(
      true,
      ChatterMigrationScheduler.isChainJob(ChatterMigrationScheduler.JOB_NAME),
      '現ジョブ名はチェーン自身'
    );
    System.assertEquals(
      true,
      ChatterMigrationScheduler.isChainJob('ChatterMigration_Legacy123'),
      '旧ジョブ名もチェーン自身'
    );
    System.assertEquals(
      false,
      ChatterMigrationScheduler.isChainJob(
        ChatterMigrationRecalcBatch.JOB_NAME
      ),
      '日次の再集計バッチはチェーンではない（落としてはいけない）'
    );
    System.assertEquals(
      false,
      ChatterMigrationScheduler.isChainJob('ChatterImageQueueProcessor'),
      '無関係なジョブはチェーンではない'
    );
    System.assertEquals(
      false,
      ChatterMigrationScheduler.isChainJob(null),
      'null は対象外'
    );
  }

  /**
   * プライマリの MergeCRM__c が「他のAccount」を指している場合（自分指しでない）も、
   * 「マージ先確定」とはみなされず、Step1 が起動されない。
   */
  @isTest
  static void testPrimaryPointingElsewhereIsSkipped() {
    Account primaryA = new Account(Name = 'Primary A');
    insert primaryA;
    primaryA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primaryA.Id];

    Account primaryC = new Account(Name = 'Primary C');
    insert primaryC;
    primaryC = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primaryC.Id];

    // primaryA は primaryC を指してしまっている（自分指しではない＝確定でない）
    primaryA.MergeCRM__c = primaryC.CrmCode__c;
    update primaryA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = primaryA.CrmCode__c
    );
    insert accB;

    FeedItem fi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Test',
      Type = 'TextPost'
    );
    insert fi;

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    List<AsyncApexJob> jobs = [
      SELECT Id
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
    System.assertEquals(
      0,
      jobs.size(),
      'プライマリが自分以外を指している場合は Step1 起動されない'
    );
  }
}
