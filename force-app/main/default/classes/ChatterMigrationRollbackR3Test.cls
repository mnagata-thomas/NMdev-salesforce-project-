/**
 * ChatterMigrationRollbackR3Test
 *
 * R3（ロールバック）で追加・変更した挙動のテスト。
 * 差分仕様書 9.4 の1〜9に対応する。
 *
 * 【既存の ChatterMigrationRollbackBatchTest との分担】
 *  復元範囲そのもの（投稿・コメント階層・添付・Event）は既存クラスで検証済み。
 *  ここでは R3 で足した「ペア指定」「試行回数」「フラグによる除外」「待機」だけを見る。
 *
 * 【テストにできなかったもの】
 *  finish の2段更新の順序（MergeCRM__c を先に null にする）は、同一トランザクション内の
 *  DML 順序なので外から観測できない。**順序そのものはコードレビューで担保する。**
 *  代わりに、その順序が守るべき不変条件（巻き戻し後の取引先が Scheduler の候補に入らない）
 *  を testAfterRollbackAccountIsNoLongerACandidate で検証している。
 */
@isTest
private class ChatterMigrationRollbackR3Test {
  // ------------------------------------------------------------------
  // ヘルパー
  // ------------------------------------------------------------------

  /** マージ先として確定済みのプライマリを作る（双方向同意） */
  private static Account newConfirmedPrimary(String name) {
    Account primary = new Account(Name = name);
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;
    return primary;
  }

  private static Account reload(Id accountId) {
    return [
      SELECT
        Id,
        CrmCode__c,
        MergeCRM__c,
        ChatterMigrated__c,
        ChatterMigrationTarget__c,
        ChatterRollbackInProgress__c,
        ChatterMigratedAccountNumber__c,
        SecondaryAccountNumber__c,
        MergeagbleFlag__c
      FROM Account
      WHERE Id = :accountId
    ];
  }

  private static List<ChatterMigrationLog__c> reloadLogs(Set<Id> logIds) {
    return [
      SELECT
        Id,
        FeedItemId__c,
        NewFeedItemId__c,
        RestoredFeedItemId__c,
        SourceAccount__c,
        TargetAccount__c,
        Step1Complete__c,
        Step2Complete__c,
        Step3Complete__c,
        RolledBack__c,
        RollbackError__c,
        RollbackAttemptCount__c
      FROM ChatterMigrationLog__c
      WHERE Id IN :logIds
    ];
  }

  private static Integer jobCount(String className) {
    return [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE ApexClass.Name = :className AND JobType = 'BatchApex'
    ];
  }

  /** 移行済みのセカンダリと、プライマリ側の新FeedItem・ログを1組作る */
  private static ChatterMigrationLog__c newMigratedPair(
    Account primary,
    String secondaryName,
    String oldFeedItemKey
  ) {
    Account secondary = new Account(
      Name = secondaryName,
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true
    );
    insert secondary;

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = '移行された投稿: ' + oldFeedItemKey,
      Type = 'TextPost'
    );
    insert newFi;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = oldFeedItemKey,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;
    return log;
  }

  // ------------------------------------------------------------------
  // 9.4-1: forLog() が同一（移行元・移行先）ペアのログだけを対象にする
  // ------------------------------------------------------------------

  @isTest
  static void testForLogTargetsOnlyMatchingPair() {
    Account primaryA = newConfirmedPrimary('Primary A');
    Account primaryB = newConfirmedPrimary('Primary B');

    // 同一の移行元に対して移行先が異なるログを2件作る。
    // （本番実測10件のように、プライマリを転用したケースの再現）
    ChatterMigrationLog__c logA = newMigratedPair(
      primaryA,
      'Shared Secondary',
      'OLD_A'
    );
    Id secondaryId = logA.SourceAccount__c;

    FeedItem otherFi = new FeedItem(
      ParentId = primaryB.Id,
      Body = '別プライマリへ移行された投稿',
      Type = 'TextPost'
    );
    insert otherFi;

    ChatterMigrationLog__c logB = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_B',
      NewFeedItemId__c = otherFi.Id,
      SourceAccount__c = secondaryId,
      TargetAccount__c = primaryB.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert logB;

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forLog(logA.Id),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    Map<Id, ChatterMigrationLog__c> after = new Map<Id, ChatterMigrationLog__c>(
      reloadLogs(new Set<Id>{ logA.Id, logB.Id })
    );

    System.assertEquals(
      true,
      after.get(logA.Id).RolledBack__c,
      '指定したペアのログは巻き戻されるべき'
    );
    System.assertEquals(
      false,
      after.get(logB.Id).RolledBack__c,
      '移行先が違うログは巻き戻してはいけない（移行元だけで絞ると巻き込む）'
    );
    System.assertEquals(
      1,
      [SELECT COUNT() FROM FeedItem WHERE Id = :otherFi.Id],
      '対象外の新FeedItemは削除してはいけない'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-2a: 移行元が未設定のログは forLog で起動前に止まる
  // ------------------------------------------------------------------

  @isTest
  static void testForLogRejectsLogWithoutSourceAccount() {
    Account primary = newConfirmedPrimary('Primary NoSource');

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = 'マージ済みで移行元が消えた投稿',
      Type = 'TextPost'
    );
    insert newFi;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_NO_SRC',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = null,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Boolean thrown = false;
    String message = '';
    try {
      ChatterMigrationRollbackBatch.forLog(log.Id);
    } catch (ChatterMigrationRollbackBatch.ChatterMigrationRollbackException e) {
      thrown = true;
      message = e.getMessage();
    }

    System.assertEquals(
      true,
      thrown,
      '移行元が未設定なら起動前に例外で止まるべき（待ってから失敗させない）'
    );
    System.assertEquals(
      true,
      message.contains('移行元取引先'),
      '理由が利用者に伝わる文言であるべき: ' + message
    );
  }

  // ------------------------------------------------------------------
  // 9.4-2b: 対象内に移行元が未設定のログが混ざったら理由を残し、新FeedItemを残す
  // ------------------------------------------------------------------

  @isTest
  static void testLogWithoutSourceRecordsErrorAndKeepsNewFeedItem() {
    Account primary = newConfirmedPrimary('Primary MixedScope');

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = '移行元が未設定の投稿',
      Type = 'TextPost'
    );
    insert newFi;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_MIXED',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = null,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forFeedItemIds(
        new Set<String>{ 'OLD_MIXED' }
      ),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    ChatterMigrationLog__c after = reloadLogs(new Set<Id>{ log.Id })[0];
    System.assertEquals(
      false,
      after.RolledBack__c,
      '復元できていないログは完了にしない'
    );
    System.assertNotEquals(null, after.RollbackError__c, '理由を残すべき');
    System.assertEquals(
      1,
      [SELECT COUNT() FROM FeedItem WHERE Id = :newFi.Id],
      '復元できていない新FeedItemは削除してはいけない（データを失わない側に倒す）'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-3: Event 差し戻しの失敗が削除判定に返る（案A）
  // ------------------------------------------------------------------

  @isTest
  static void testEventRevertFailureIsReturnedToDeleteDecision() {
    // バッチからは失敗する Event 更新を作れないため、偽の SaveResult でこの分岐を通す。
    Account primary = newConfirmedPrimary('Primary EventFail');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'EventFail B',
      'OLD_EVT'
    );

    // FeedType__c は必須かつ制限付き選択リストで、既定値が
    // CASE($User.DepartmentList__c, ...) のため部署未設定ユーザーでは空になる。
    // 空だと依存選択リスト BreedType__c の既定値「未分類」が
    // INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST で落ちる。**必ず明示する。**
    // ActivityReportFlag__c = false は Opportunity_C_NextEvent2 を起動させないため。
    Event evt = new Event(
      Subject = 'TEST R3 EVENT REVERT FAIL',
      ChatterId__c = log.NewFeedItemId__c,
      WhatId = primary.Id,
      Destination__c = primary.Id,
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );
    insert evt;

    Database.SaveResult failed = (Database.SaveResult) JSON.deserialize(
      '{"success":false,"errors":[{"message":"UNABLE_TO_LOCK_ROW","statusCode":"UNABLE_TO_LOCK_ROW","fields":[]}]}',
      Database.SaveResult.class
    );

    Id newFeedItemId = (Id) log.NewFeedItemId__c;
    Map<Id, String> errorByNewId = new Map<Id, String>();

    ChatterMigrationRollbackBatch batch = ChatterMigrationRollbackBatch.forLog(
      log.Id
    );
    batch.collectEventRevertFailures(
      new List<Database.SaveResult>{ failed },
      new List<Event>{ evt },
      new List<Id>{ newFeedItemId },
      errorByNewId
    );

    System.assertEquals(
      true,
      errorByNewId.containsKey(newFeedItemId),
      'Event 差し戻しの失敗は errorByNewId に返らなければならない。' +
      '返らないと新FeedItemが削除され、その Event が削除済みIdを指したまま残る'
    );
    System.assertEquals(
      true,
      errorByNewId.get(newFeedItemId).contains('Event差し戻し失敗'),
      '理由が Event の失敗であることが分かる文言であるべき'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-5: RollbackAttemptCount__c が実行ごとに +1 される
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackAttemptCountIncrementsEachRun() {
    Account primary = newConfirmedPrimary('Primary Attempts');

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = '試行回数チェック',
      Type = 'TextPost'
    );
    insert newFi;

    // 移行元を未設定にして「必ず失敗するログ」にする（再実行の対象に残り続ける）
    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_ATTEMPT',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = null,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forFeedItemIds(
        new Set<String>{ 'OLD_ATTEMPT' }
      ),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    ChatterMigrationLog__c afterFirst = reloadLogs(new Set<Id>{ log.Id })[0];
    System.assertEquals(
      1,
      afterFirst.RollbackAttemptCount__c,
      '1回目の実行で1になるべき（null からの加算）'
    );

    // 2回目は execute を直接呼ぶ（stopTest 後に非同期は動かない）
    ChatterMigrationRollbackBatch second = ChatterMigrationRollbackBatch.forFeedItemIds(
      new Set<String>{ 'OLD_ATTEMPT' }
    );
    second.execute(null, reloadLogs(new Set<Id>{ log.Id }));

    ChatterMigrationLog__c afterSecond = reloadLogs(new Set<Id>{ log.Id })[0];
    System.assertEquals(
      2,
      afterSecond.RollbackAttemptCount__c,
      '2回目の実行で2になるべき（「1回失敗」と「詰まっている」を区別するための値）'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-6a: ロールバック中の取引先は候補検出から外れる
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackInProgressExcludesCandidatePick() {
    Account primary = newConfirmedPrimary('Primary CandidateGuard');

    Account secondary = new Account(
      Name = 'RollbackInProgress B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false,
      ChatterRollbackInProgress__c = true
    );
    insert secondary;

    insert new FeedItem(
      ParentId = secondary.Id,
      Body = 'Test',
      Type = 'TextPost'
    );

    Account before = reload(secondary.Id);
    System.assertEquals(
      true,
      before.ChatterMigrationTarget__c,
      '前提: 移行対象の数式は成立している'
    );
    System.assertEquals(
      true,
      before.ChatterRollbackInProgress__c,
      '前提: ロールバック中フラグが立っている'
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assertEquals(
      0,
      jobCount('ChatterMigrationStep1Batch'),
      'ロールバック中の取引先は候補検出から外れるべき'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-6b: セルフヒーリング Step1.5 判定から外れる
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackInProgressExcludesSelfHealingStep1_5() {
    Account primary = newConfirmedPrimary('Primary Heal15');

    Account secondary = new Account(
      Name = 'Heal15 B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false,
      ChatterRollbackInProgress__c = true
    );
    insert secondary;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_HEAL15',
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assertEquals(
      0,
      jobCount('ChatterMigrationStep1_5Batch'),
      'ロールバック中の取引先はセルフヒーリング Step1.5 の対象にならないべき'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-6c: セルフヒーリング Step3 判定から外れる
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackInProgressExcludesSelfHealingStep3() {
    Account primary = newConfirmedPrimary('Primary Heal3');

    Account secondary = new Account(
      Name = 'Heal3 B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false,
      ChatterRollbackInProgress__c = true
    );
    insert secondary;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_HEAL3',
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = false,
      RolledBack__c = false
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assertEquals(
      0,
      jobCount('ChatterMigrationStep3Batch'),
      'ロールバック中の取引先はセルフヒーリング Step3 の対象にならないべき'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-7: ロールバック中の MergeagbleFlag__c が false になる
  // ------------------------------------------------------------------

  @isTest
  static void testMergeagbleFlagIsFalseWhileRollbackInProgress() {
    Account primary = newConfirmedPrimary('Primary FlagCheck');

    Account secondary = new Account(
      Name = 'FlagCheck B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true
    );
    insert secondary;

    // 2カウンタを一致させ、マージ可能フラグが立つ状態を作る
    update new Account(
      Id = primary.Id,
      SecondaryAccountNumber__c = 1,
      ChatterMigratedAccountNumber__c = 1
    );

    Account beforeFlag = reload(primary.Id);
    System.assertEquals(
      true,
      beforeFlag.MergeagbleFlag__c,
      '前提: 2カウンタが一致していればマージ可能フラグが立つ（件数 ' +
        beforeFlag.SecondaryAccountNumber__c +
        ' / ' +
        beforeFlag.ChatterMigratedAccountNumber__c +
        '）'
    );

    update new Account(Id = primary.Id, ChatterRollbackInProgress__c = true);

    Account afterFlag = reload(primary.Id);
    System.assertEquals(
      false,
      afterFlag.MergeagbleFlag__c,
      'ロールバック中はマージ可能フラグを false にして標準マージの入口を閉じるべき'
    );
  }

  // ------------------------------------------------------------------
  // セカンダリ0件では 0 = 0 でマージ可能にならない（R3 で追加した条件）
  // ------------------------------------------------------------------

  @isTest
  static void testZeroSecondariesIsNotMergeable() {
    // 巻き戻し完了後の状態を再現する。
    // 唯一のセカンダリを巻き戻すと再集計で2カウンタが両方 0 になり、
    // 「移行済み件数 = セカンダリ件数」が 0 = 0 で成立してしまう。
    // マージする相手が居ないのにカードが出るため、条件を足して塞いだ。
    // 2026-08-31 に dev の実機検証（A6-1）で発見した穴である。
    Account primary = newConfirmedPrimary('Primary ZeroSec');
    update new Account(
      Id = primary.Id,
      SecondaryAccountNumber__c = 0,
      ChatterMigratedAccountNumber__c = 0
    );

    Account after = reload(primary.Id);
    System.assertEquals(
      0,
      after.SecondaryAccountNumber__c,
      '前提: セカンダリ件数が0である'
    );
    System.assertEquals(
      0,
      after.ChatterMigratedAccountNumber__c,
      '前提: 移行済み件数が0である'
    );
    System.assertEquals(
      false,
      after.MergeagbleFlag__c,
      'セカンダリが0件なら、2カウンタが一致していてもマージ可能にしてはいけない'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-8: finish はフラグを必ず戻す（失敗時も）
  // ------------------------------------------------------------------

  @isTest
  static void testFlagIsClearedInFinishEvenWhenRollbackFails() {
    Account primary = newConfirmedPrimary('Primary FlagClear');

    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = 'フラグ解除チェック',
      Type = 'TextPost'
    );
    insert newFi;

    Account secondary = new Account(
      Name = 'FlagClear B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true
    );
    insert secondary;

    // 新FeedItemを消して「必ず失敗する」状態にする
    delete newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_FLAGCLEAR',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );

    ChatterMigrationRollbackBatch.setRollbackInProgress(
      new Set<Id>{ secondary.Id, primary.Id },
      true
    );
    System.assertEquals(
      true,
      reload(secondary.Id).ChatterRollbackInProgress__c,
      '前提: フラグが立っている'
    );

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forSourceAndTarget(
        secondary.Id,
        primary.Id
      ),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    System.assertEquals(
      false,
      reload(secondary.Id).ChatterRollbackInProgress__c,
      '失敗しても移行元のフラグは戻すべき（戻し忘れると静かに移行対象外になる）'
    );
    System.assertEquals(
      false,
      reload(primary.Id).ChatterRollbackInProgress__c,
      '失敗しても移行先のフラグは戻すべき'
    );
  }

  // ------------------------------------------------------------------
  // 9.4-9 の不変条件: 巻き戻し後の取引先は Scheduler の候補に入らない
  // ------------------------------------------------------------------

  @isTest
  static void testAfterRollbackAccountIsNoLongerACandidate() {
    Account primary = newConfirmedPrimary('Primary NoRepick');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'NoRepick B',
      'OLD_REPICK'
    );
    Id secondaryId = log.SourceAccount__c;

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forLog(log.Id),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    Account after = reload(secondaryId);
    System.assertEquals(
      null,
      after.MergeCRM__c,
      'MergeCRM__c が null になっていること（これが Scheduler の再ピックを物理的に防ぐ）'
    );
    System.assertEquals(
      false,
      after.ChatterMigrated__c,
      '移行完了フラグは戻っていること'
    );
    System.assertEquals(
      false,
      after.ChatterMigrationTarget__c,
      '移行対象の数式が false になり、候補検出に入らないこと'
    );
  }

  // ------------------------------------------------------------------
  // 待機ジョブ: 要求でフラグが立ち、ジョブが登録される
  // ------------------------------------------------------------------

  @isTest
  static void testWaiterRequestSetsFlagsAndSchedulesJob() {
    Account primary = newConfirmedPrimary('Primary WaiterReq');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterReq B',
      'OLD_WREQ'
    );
    Id secondaryId = log.SourceAccount__c;

    // 【重要】Test.startTest()/stopTest() で囲んではいけない。
    // stopTest() は「テスト中に登録されたスケジュール Apex」をその場で実行するため、
    // 待機ジョブが発火して自分の CronTrigger を abort し、isPending() が false になる。
    // ここで確認したいのは「登録された直後の状態」なので、非同期を回さずに検証する。
    Id cronId = ChatterMigrationRollbackWaiter.requestForLog(log.Id);

    System.assertNotEquals(null, cronId, '待機ジョブが登録されるべき');
    System.assertEquals(
      true,
      reload(secondaryId).ChatterRollbackInProgress__c,
      '移行元にフラグが立つべき'
    );
    System.assertEquals(
      true,
      reload(primary.Id).ChatterRollbackInProgress__c,
      '移行先にもフラグが立つべき（マージ可能フラグを閉じるため）'
    );
    System.assertEquals(
      true,
      ChatterMigrationRollbackWaiter.isPending(),
      '待機中として検知できるべき（Scheduler のガードがここを見る）'
    );
  }

  // ------------------------------------------------------------------
  // 待機ジョブ: 実行中バッチが0件ならロールバックを起動する
  // ------------------------------------------------------------------

  @isTest
  static void testWaiterLaunchesWhenNoActiveBatches() {
    Account primary = newConfirmedPrimary('Primary WaiterGo');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterGo B',
      'OLD_WGO'
    );

    ChatterMigrationRollbackWaiter.activeBatchOverrideForTest = 0;

    Test.startTest();
    new ChatterMigrationRollbackWaiter(log.Id).execute(null);
    Test.stopTest();

    System.assertEquals(
      true,
      ChatterMigrationRollbackWaiter.lastLaunched,
      '実行中バッチが0件ならロールバックを起動すべき'
    );
    System.assertEquals(
      false,
      ChatterMigrationRollbackWaiter.lastGaveUp,
      '打ち切りにはならないべき'
    );
  }

  // ------------------------------------------------------------------
  // 待機ジョブ: 実行中バッチがある間は再登録して待つ
  // ------------------------------------------------------------------

  @isTest
  static void testWaiterReschedulesWhileBatchesActive() {
    Account primary = newConfirmedPrimary('Primary WaiterWait');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterWait B',
      'OLD_WWAIT'
    );

    ChatterMigrationRollbackWaiter.activeBatchOverrideForTest = 2;

    Test.startTest();
    new ChatterMigrationRollbackWaiter(log.Id).execute(null);
    Test.stopTest();

    System.assertEquals(
      false,
      ChatterMigrationRollbackWaiter.lastLaunched,
      '実行中バッチがある間はロールバックを起動してはいけない'
    );
    System.assertEquals(
      false,
      ChatterMigrationRollbackWaiter.lastGaveUp,
      '1回目で打ち切ってはいけない'
    );
    System.assertEquals(
      true,
      ChatterMigrationRollbackWaiter.isPending(),
      '1分後に自分を再登録しているべき'
    );
  }

  // ------------------------------------------------------------------
  // 待機ジョブ: 上限に達したらフラグを戻して打ち切る
  // ------------------------------------------------------------------

  @isTest
  static void testWaiterGivesUpAtLimitAndClearsFlag() {
    Account primary = newConfirmedPrimary('Primary WaiterLimit');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterLimit B',
      'OLD_WLIM'
    );
    Id secondaryId = log.SourceAccount__c;

    ChatterMigrationRollbackBatch.setRollbackInProgress(
      new Set<Id>{ secondaryId, primary.Id },
      true
    );
    ChatterMigrationRollbackWaiter.activeBatchOverrideForTest = 1;

    Test.startTest();
    new ChatterMigrationRollbackWaiter(
        log.Id,
        ChatterMigrationRollbackWaiter.MAX_ATTEMPTS
      )
      .execute(null);
    Test.stopTest();

    System.assertEquals(
      true,
      ChatterMigrationRollbackWaiter.lastGaveUp,
      '上限に達したら打ち切るべき（システムをブロックしたまま放置しない）'
    );
    System.assertEquals(
      false,
      ChatterMigrationRollbackWaiter.lastLaunched,
      '打ち切り時にロールバックを起動してはいけない'
    );
    System.assertEquals(
      false,
      reload(secondaryId).ChatterRollbackInProgress__c,
      '打ち切り時はフラグを戻すべき'
    );
    System.assertEquals(
      false,
      reload(primary.Id).ChatterRollbackInProgress__c,
      '打ち切り時は移行先のフラグも戻すべき'
    );
  }

  // ------------------------------------------------------------------
  // 待機ジョブ: 手動取り消しでフラグも戻る
  // ------------------------------------------------------------------

  @isTest
  static void testWaiterCancelForLogClearsFlag() {
    Account primary = newConfirmedPrimary('Primary WaiterCancel');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterCancel B',
      'OLD_WCAN'
    );
    Id secondaryId = log.SourceAccount__c;

    // stopTest() で待機ジョブが発火してしまうため、非同期は回さずに検証する
    ChatterMigrationRollbackWaiter.requestForLog(log.Id);
    ChatterMigrationRollbackWaiter.cancelForLog(log.Id);

    System.assertEquals(
      false,
      reload(secondaryId).ChatterRollbackInProgress__c,
      '手動取り消しでフラグも戻すべき（ジョブを落とすだけでは足りない）'
    );
    // 待機ジョブの abort は同一トランザクション内では失敗しうる（登録直後の
    // CronTrigger を落とす操作）。ここで確認したいのはフラグが戻ることなので、
    // ジョブの残存は判定に使わない。
  }

  // ------------------------------------------------------------------
  // 待機中は Scheduler が新規チェーンを起動しない（R3 のガード）
  // ------------------------------------------------------------------

  @isTest
  static void testSchedulerSkipsWhileWaiterPending() {
    // 巻き戻しとは**無関係**の、移行対象として成立している取引先を用意する。
    // ロールバック中フラグは立てないので、フラグによる除外では止まらない。
    // 止まるとすれば待機ジョブのガードによる。
    Account primary = newConfirmedPrimary('Primary WaiterGuard');
    Account unrelated = new Account(
      Name = 'WaiterGuard Unrelated',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false
    );
    insert unrelated;
    insert new FeedItem(
      ParentId = unrelated.Id,
      Body = 'Test',
      Type = 'TextPost'
    );

    Account before = reload(unrelated.Id);
    System.assertEquals(
      true,
      before.ChatterMigrationTarget__c,
      '前提: この取引先は移行対象として成立している'
    );
    System.assertEquals(
      false,
      before.ChatterRollbackInProgress__c,
      '前提: ロールバック中フラグは立てていない（フラグでは止まらない状態）'
    );

    // 別の取引先のロールバックを要求して待機ジョブだけを登録する。
    // 【重要】Test.startTest() の外で登録する。stopTest() は登録済みの
    // スケジュール Apex を実行するため、内側で登録すると待機ジョブが
    // 発火して CronTrigger が消え、isPending() が false になる。
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'WaiterGuard Target',
      'OLD_WGUARD'
    );
    ChatterMigrationRollbackWaiter.requestForLog(log.Id);
    System.assertEquals(
      true,
      ChatterMigrationRollbackWaiter.isPending(),
      '前提: 待機ジョブが登録されている'
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    // 判定は stopTest の前に行う（理由は
    // testSchedulerSkipsWhileRollbackBatchRunning のコメントと同じ）
    Integer step1DuringTest = jobCount('ChatterMigrationStep1Batch');
    Test.stopTest();

    System.assertEquals(
      0,
      step1DuringTest,
      '待機ジョブが登録されている間は、無関係の取引先でも新規チェーンを起動してはいけない。' +
      'ここが漏れると待機が永久に終わらない'
    );
  }

  // ------------------------------------------------------------------
  // ロールバック実行中は Scheduler が移行チェーンを起動しない
  // ------------------------------------------------------------------

  @isTest
  static void testSchedulerSkipsWhileRollbackBatchRunning() {
    // 既存の ChatterMigrationSchedulerTest.testGuardSkipsWhenBatchAlreadyRunning は
    // Step1Batch で「実行中」を作っており、ChatterMigrationRollbackBatch では
    // 検証していなかった。ガードの IN 列挙に入っているだけで、
    // 実行中を作って確かめたテストが無い状態だった。
    Account primary = newConfirmedPrimary('Primary RbRunning');

    // 巻き戻しとは無関係の、移行対象として成立している取引先
    Account unrelated = new Account(
      Name = 'RbRunning Unrelated',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false
    );
    insert unrelated;
    insert new FeedItem(
      ParentId = unrelated.Id,
      Body = 'Test',
      Type = 'TextPost'
    );
    System.assertEquals(
      true,
      reload(unrelated.Id).ChatterMigrationTarget__c,
      '前提: この取引先は移行対象として成立している'
    );

    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'RbRunning Target',
      'OLD_RBRUN'
    );

    Test.startTest();
    // 先にロールバックを起動して「実行中（Queued）」の状態を作る
    Id rbJobId = Database.executeBatch(
      ChatterMigrationRollbackBatch.forLog(log.Id),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );

    // 【診断】ガードが見る条件で、この時点で何が見えているかを記録する。
    // テストが落ちたときに原因（行が無い／JobType が違う／Status が違う）が
    // 判別できるようにするため、失敗メッセージに載せる。
    String rbRow = '(row not found)';
    for (AsyncApexJob j : [
      SELECT Id, ApexClass.Name, JobType, Status
      FROM AsyncApexJob
      WHERE Id = :rbJobId
    ]) {
      rbRow = j.ApexClass.Name + '/' + j.JobType + '/' + j.Status;
    }
    Integer guardSees = [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        JobType = 'BatchApex'
        AND Status IN ('Queued', 'Preparing', 'Processing', 'Holding')
        AND ApexClass.Name = 'ChatterMigrationRollbackBatch'
    ];

    // この状態で Scheduler を回す
    new ChatterMigrationScheduler().execute(null);

    // 【重要】判定は Test.stopTest() の**前**に行う。
    // execute() は finally で scheduleNext() を呼び、自分自身を1分後に登録する。
    // stopTest() はテスト中に登録されたスケジュール Apex を実行するため、
    // **stopTest の後に数えると「2回目の Scheduler 実行」の結果まで混ざる。**
    // そのときロールバックバッチは既に完走している可能性があり、
    // ガードが通って Step1 が起動する。ここで見たいのは
    // 「1回目の execute() がガードでスキップしたか」だけである。
    Integer step1DuringTest = jobCount('ChatterMigrationStep1Batch');

    Test.stopTest();

    System.assertEquals(
      0,
      step1DuringTest,
      'ロールバック実行中は移行チェーンを起動してはいけない。' +
        '起動すると、まだ RolledBack__c = false のログを移行側が拾って再移行する' +
        ' [診断] rollbackJob=' +
        rbRow +
        ' / ガードが見た件数=' +
        guardSees
    );
  }

  // ------------------------------------------------------------------
  // ワンライナー起動（匿名Apex 経路）でもフラグが立つ
  // ------------------------------------------------------------------

  @isTest
  static void testRunForSourceAccountsSetsFlagAndRollsBack() {
    Account primary = newConfirmedPrimary('Primary OneLiner');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'OneLiner B',
      'OLD_ONELINER'
    );
    Id secondaryId = log.SourceAccount__c;

    Test.startTest();
    Id jobId = ChatterMigrationRollbackBatch.runForSourceAccounts(
      new Set<Id>{ secondaryId }
    );
    Test.stopTest();

    System.assertNotEquals(null, jobId, 'バッチが起動されるべき');
    System.assertEquals(
      true,
      reloadLogs(new Set<Id>{ log.Id })[0].RolledBack__c,
      '巻き戻しが完了しているべき'
    );
    // 起動時に立てたフラグは finish で戻る
    System.assertEquals(
      false,
      reload(secondaryId).ChatterRollbackInProgress__c,
      'finish でフラグが戻っているべき'
    );
  }

  // ------------------------------------------------------------------
  // 日次バッチ: 滞留したフラグを掃除する
  // ------------------------------------------------------------------

  @isTest
  static void testDailyBatchClearsStaleRollbackFlag() {
    Account primary = newConfirmedPrimary('Primary Stale');

    Account secondary = new Account(
      Name = 'Stale B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterRollbackInProgress__c = true
    );
    insert secondary;

    // @isTest はスケジュール済みジョブを分離しないため、組織側に待機ジョブが
    // 存在する場合は「掃除しない」が正しい挙動になる。両方の期待値を書き分ける。
    Boolean waiterPending = ChatterMigrationRollbackWaiter.isPending();

    Test.startTest();
    Integer cleared = ChatterMigrationRecalcBatch.clearStaleRollbackFlags();
    Test.stopTest();

    if (waiterPending) {
      System.assertEquals(
        0,
        cleared,
        '待機ジョブがあるなら掃除しないのが正しい（走っている最中に落とすと再移行が起きる）'
      );
      System.assertEquals(
        true,
        reload(secondary.Id).ChatterRollbackInProgress__c,
        '待機中はフラグを残すべき'
      );
    } else {
      System.assertEquals(true, cleared >= 1, '滞留していたフラグを掃除すべき');
      System.assertEquals(
        false,
        reload(secondary.Id).ChatterRollbackInProgress__c,
        '実行中のロールバックが無いのに true のままなら false に戻すべき'
      );
    }
  }

  // ------------------------------------------------------------------
  // 日次バッチ: 待機中は掃除しない
  // ------------------------------------------------------------------

  @isTest
  static void testDailyBatchSkipsCleanupWhileWaiterPending() {
    Account primary = newConfirmedPrimary('Primary StaleSkip');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'StaleSkip B',
      'OLD_SKIP'
    );
    Id secondaryId = log.SourceAccount__c;

    // stopTest() で待機ジョブが発火してしまうため、非同期は回さずに検証する
    ChatterMigrationRollbackWaiter.requestForLog(log.Id);
    Integer cleared = ChatterMigrationRecalcBatch.clearStaleRollbackFlags();

    System.assertEquals(
      0,
      cleared,
      '待機ジョブが登録されている間は掃除してはいけない'
    );
    System.assertEquals(
      true,
      reload(secondaryId).ChatterRollbackInProgress__c,
      '待機中のフラグは残すべき'
    );
  }
}
