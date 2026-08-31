/**
 * ChatterMigrationRollbackControllerTest
 *
 * R3 フェーズB（LWC のコントローラ）のテスト。
 *
 * 【何を検証するか】
 *  コントローラの責務は「実行前に見せる内容を集める」「待機ジョブを登録する」の2つだけ。
 *  復元そのものは ChatterMigrationRollbackBatchTest / ChatterMigrationRollbackR3Test で
 *  検証済みなので、ここでは**画面に返る判定と件数**だけを見る。
 *
 * 【ガードを足したら必ずテストを1本足す】
 *  R2・R3 で「ガードは書いたがその状態を作るテストが無い」を3回やった。
 *  blockReason を返す分岐は5つあり、5つすべてに対応するテストを置いている。
 *   ① ログ未指定           testPreCheckWithNullLogIdIsBlocked
 *   ② ログが無い           testPreCheckWithUnknownLogIdIsBlocked
 *   ③ 移行元が無い         testPreCheckWithoutSourceAccountIsBlocked
 *   ④ 権限が無い           testPreCheckWithoutPermissionIsBlocked
 *   ⑤ 未ロールバック0件     testPreCheckWithAllLogsRolledBackIsBlocked
 *   ⑥ 待機中              testPreCheckBlockedWhileWaiterPending
 *   ⑦ 既に実行中           testPreCheckBlockedWhenAlreadyInProgress
 *
 * 【Test.stopTest() の扱い】
 *  stopTest() は登録済みの Schedulable を発火させる。待機ジョブを登録する検証は
 *  startTest/stopTest の外で行い、「1回の呼び出しが何をしたか」を見る判定は
 *  必ず stopTest() の**前**に取る。R3 で3回踏んだ罠。
 */
@isTest
private class ChatterMigrationRollbackControllerTest {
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
      SELECT Id, CrmCode__c, Name, ChatterRollbackInProgress__c
      FROM Account
      WHERE Id = :accountId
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
    return newMigratedLogFor(primary, secondary, oldFeedItemKey);
  }

  /** 既にあるセカンダリに対して、移行済みログを1件足す */
  private static ChatterMigrationLog__c newMigratedLogFor(
    Account primary,
    Account secondary,
    String oldFeedItemKey
  ) {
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
  // 正常系: ペア情報と件数が返る
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckReturnsPairAndCounts() {
    Account primary = newConfirmedPrimary('Primary PC1');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'PC1 Secondary',
      'OLD_PC1'
    );
    Account secondary = reload(log.SourceAccount__c);

    // 復元対象に含まれるもの: コメント1件、参照が戻る Event 1件
    insert new FeedComment(
      // NewFeedItemId__c は Text 項目。Id 型の項目には明示キャストが必要。
      FeedItemId = (Id) log.NewFeedItemId__c,
      CommentBody = 'PC1 コメント'
    );
    insert new Event(
      Subject = 'TEST PC1 EVENT',
      ChatterId__c = log.NewFeedItemId__c,
      WhatId = primary.Id,
      Destination__c = primary.Id,
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.areEqual(
      secondary.Id,
      pc.sourceAccountId,
      '移行元取引先Idが返ること'
    );
    Assert.areEqual(
      secondary.Name,
      pc.sourceAccountName,
      '移行元取引先名が返ること'
    );
    Assert.areEqual(
      secondary.CrmCode__c,
      pc.sourceCrmCode,
      '移行元CRMコードが返ること'
    );
    Assert.areEqual(primary.Id, pc.targetAccountId, '移行先取引先Idが返ること');
    Assert.areEqual(
      primary.CrmCode__c,
      pc.targetCrmCode,
      '移行先CRMコードが返ること'
    );
    Assert.areEqual(1, pc.targetLogCount, '対象ログは1件');
    Assert.areEqual(1, pc.feedItemCount, '削除される新FeedItemは1件');
    Assert.areEqual(1, pc.commentCount, '削除されるコメントは1件');
    Assert.areEqual(
      0,
      pc.attachmentCount,
      '添付は作っていないので0件（クエリが通ること自体も確認している）'
    );
    Assert.areEqual(1, pc.eventCount, '参照が戻る Event は1件');
    Assert.isFalse(
      pc.countsAreApproximate,
      '上限に達していないので概算フラグは立たない'
    );
    Assert.isTrue(pc.canRun, '実行可能と判定されること');
    Assert.isNull(pc.blockReason, '実行可能なら理由は空');
    Assert.isFalse(pc.alreadyInProgress, '実行中ではない');
    Assert.isFalse(pc.waiterPending, '待機中ではない');
    Assert.areEqual(0, pc.warnings.size(), '他の移行先が無いので警告は出ない');
  }

  // ------------------------------------------------------------------
  // ① ログ未指定
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWithNullLogIdIsBlocked() {
    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      null
    );
    Test.stopTest();

    Assert.isFalse(pc.canRun, 'ログ未指定では実行不可');
    Assert.areEqual(
      'ログが指定されていません。',
      pc.blockReason,
      '理由が画面に出せる日本語で返ること'
    );
  }

  // ------------------------------------------------------------------
  // ② ログが存在しない
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWithUnknownLogIdIsBlocked() {
    // 実在した Id を使う。形式は正しいがレコードは無い状態を作る。
    ChatterMigrationLog__c gone = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_GONE'
    );
    insert gone;
    Id goneId = gone.Id;
    delete gone;

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      goneId
    );
    Test.stopTest();

    Assert.isFalse(pc.canRun, '存在しないログでは実行不可');
    Assert.areEqual(
      '指定された移行ログが見つかりません。',
      pc.blockReason,
      '理由が返ること'
    );
  }

  // ------------------------------------------------------------------
  // ③ 移行元が設定されていない（マージ済みで取引先が消えた場合）
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWithoutSourceAccountIsBlocked() {
    Account primary = newConfirmedPrimary('Primary NoSrc');
    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = '移行元不明の投稿',
      Type = 'TextPost'
    );
    insert newFi;
    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_NOSRC',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = null,
      TargetAccount__c = primary.Id,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.isFalse(pc.canRun, '移行元が無ければ復元できないので実行不可');
    Assert.isTrue(
      pc.blockReason.contains('移行元取引先が設定されていない'),
      '理由に移行元不在が含まれること: 実際=' + pc.blockReason
    );
    Assert.areEqual(
      primary.Id,
      pc.targetAccountId,
      '移行先だけは画面に出せるよう返しておくこと'
    );
  }

  // ------------------------------------------------------------------
  // ④ 権限が無い
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWithoutPermissionIsBlocked() {
    Account primary = newConfirmedPrimary('Primary NoPerm');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'NoPerm Secondary',
      'OLD_NOPERM'
    );

    ChatterMigrationRollbackController.permissionOverrideForTest = false;

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.isFalse(pc.canRun, '権限が無ければ実行不可');
    Assert.isTrue(
      pc.blockReason.contains('権限がありません'),
      '理由に権限不足が含まれること: 実際=' + pc.blockReason
    );
    Assert.areEqual(
      0,
      pc.targetLogCount,
      '権限が無い時点で打ち切るため、件数の集計まで進まないこと'
    );
  }

  // ------------------------------------------------------------------
  // ⑤ 未ロールバックのログが無い
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWithAllLogsRolledBackIsBlocked() {
    Account primary = newConfirmedPrimary('Primary Done');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'Done Secondary',
      'OLD_DONE'
    );
    log.RolledBack__c = true;
    update log;

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.isFalse(pc.canRun, '巻き戻すものが無ければ実行不可');
    Assert.areEqual(0, pc.targetLogCount, '対象ログは0件');
    Assert.isTrue(
      pc.blockReason.contains('未ロールバックのログがありません'),
      '理由が返ること: 実際=' + pc.blockReason
    );
  }

  // ------------------------------------------------------------------
  // ⑥ 待機中
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckBlockedWhileWaiterPending() {
    Account primaryA = newConfirmedPrimary('Primary WaitA');
    ChatterMigrationLog__c logA = newMigratedPair(
      primaryA,
      'WaitA Secondary',
      'OLD_WAITA'
    );

    // 別ペア。フラグは立たないので「待機中」でしか止まらない。
    Account primaryB = newConfirmedPrimary('Primary WaitB');
    ChatterMigrationLog__c logB = newMigratedPair(
      primaryB,
      'WaitB Secondary',
      'OLD_WAITB'
    );

    // stopTest() で待機ジョブが発火し、自分の CronTrigger を落としてしまうため、
    // 登録と判定は startTest/stopTest の外で行う。
    ChatterMigrationRollbackWaiter.requestForLog(logA.Id);
    Assert.isTrue(
      ChatterMigrationRollbackWaiter.isPending(),
      '前提: 待機ジョブが登録されていること'
    );

    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      logB.Id
    );

    Assert.isTrue(pc.waiterPending, '待機中が画面に伝わること');
    Assert.isFalse(
      pc.canRun,
      '別のロールバックが待機中なら実行不可（2本同時に走らせない）'
    );
    Assert.isTrue(
      pc.blockReason.contains('待機中'),
      '理由が返ること: 実際=' + pc.blockReason
    );

    ChatterMigrationRollbackWaiter.cancelForLog(logA.Id);
  }

  // ------------------------------------------------------------------
  // ⑦ 既に実行中
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckBlockedWhenAlreadyInProgress() {
    Account primary = newConfirmedPrimary('Primary InProg');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'InProg Secondary',
      'OLD_INPROG'
    );

    // 待機ジョブは登録せず、フラグだけ立てる。
    // これで「待機中」ではなく「既に実行中」の分岐に入ることを保証する。
    ChatterMigrationRollbackBatch.setRollbackInProgress(
      new Set<Id>{ log.SourceAccount__c, primary.Id },
      true
    );

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.isFalse(
      pc.waiterPending,
      '前提: 待機ジョブは登録していない（別分岐であることの確認）'
    );
    Assert.isTrue(pc.alreadyInProgress, '実行中が画面に伝わること');
    Assert.isFalse(pc.canRun, '実行中なら重ねて実行しない');
    Assert.isTrue(
      pc.blockReason.contains('既にロールバック実行中'),
      '理由が返ること: 実際=' + pc.blockReason
    );
  }

  // ------------------------------------------------------------------
  // 移行チェーン稼働中は「止めない」。案内だけ出す。
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckNoticesWhenChainRunningButStillAllowsRun() {
    Account primaryA = newConfirmedPrimary('Primary ChainA');
    ChatterMigrationLog__c logA = newMigratedPair(
      primaryA,
      'ChainA Secondary',
      'OLD_CHAINA'
    );
    Account primaryB = newConfirmedPrimary('Primary ChainB');
    ChatterMigrationLog__c logB = newMigratedPair(
      primaryB,
      'ChainB Secondary',
      'OLD_CHAINB'
    );

    Test.startTest();
    // startTest 内で登録したバッチは stopTest まで Queued のまま AsyncApexJob に残る。
    // これで「稼働中」の状態を実際に作れる。
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forLog(logB.Id),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );

    // **判定は stopTest() の前に取る。**stopTest 後はジョブが Completed になり
    // 稼働中ではなくなる。
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      logA.Id
    );
    Boolean chainRunning = pc.chainRunning;
    Boolean canRun = pc.canRun;
    Integer noticeCount = pc.notices.size();
    Test.stopTest();

    Assert.isTrue(
      chainRunning,
      '稼働中のバッチを検知すること（AsyncApexJob の Queued を見ている）'
    );
    Assert.isTrue(
      canRun,
      '稼働中でも実行は止めない（待機ジョブが空くまで待つ設計）'
    );
    Assert.isTrue(noticeCount > 0, '待つことになる旨を案内すること');
  }

  // ------------------------------------------------------------------
  // 同一移行元に別の移行先がある場合の警告
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckWarnsWhenSourceHasAnotherTarget() {
    Account primaryX = newConfirmedPrimary('Primary MultiX');
    Account primaryY = newConfirmedPrimary('Primary MultiY');

    ChatterMigrationLog__c logX = newMigratedPair(
      primaryX,
      'Multi Secondary',
      'OLD_MULTIX'
    );
    Account secondary = reload(logX.SourceAccount__c);
    // 同じ移行元から別の移行先へのログを2件足す
    newMigratedLogFor(primaryY, secondary, 'OLD_MULTIY1');
    newMigratedLogFor(primaryY, secondary, 'OLD_MULTIY2');

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      logX.Id
    );
    Test.stopTest();

    Assert.isTrue(pc.canRun, '別の移行先があっても実行はできる');
    Assert.areEqual(1, pc.targetLogCount, '巻き戻すのは選択したペアのログだけ');
    Assert.areEqual(1, pc.warnings.size(), '警告が1件出ること');
    Assert.isTrue(
      pc.warnings[0].contains('2 件'),
      '残る他ペアの件数を具体的に伝えること: 実際=' + pc.warnings[0]
    );
    Assert.isTrue(
      pc.notices.size() > 0,
      '移行元の項目が変わらない旨を案内すること'
    );
  }

  // ------------------------------------------------------------------
  // 新FeedItemId が Id として不正なログは集計から外す
  // ------------------------------------------------------------------

  @isTest
  static void testPreCheckIgnoresInvalidNewFeedItemId() {
    Account primary = newConfirmedPrimary('Primary BadId');
    Account secondary = new Account(
      Name = 'BadId Secondary',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true
    );
    insert secondary;

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_BADID',
      NewFeedItemId__c = 'これはIdではない',
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primary.Id,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    ChatterMigrationRollbackController.PreCheck pc = ChatterMigrationRollbackController.getPreCheck(
      log.Id
    );
    Test.stopTest();

    Assert.areEqual(1, pc.targetLogCount, '対象ログとしては数えること');
    Assert.areEqual(
      0,
      pc.feedItemCount,
      'Id に変換できない値は件数の集計から外すこと（例外で画面を落とさない）'
    );
    Assert.areEqual(0, pc.eventCount, 'Event も0件');
    Assert.isTrue(pc.canRun, '集計できなくても実行判定は通ること');
  }

  // ------------------------------------------------------------------
  // 実行要求: 待機ジョブが登録され、フラグが立つ
  // ------------------------------------------------------------------

  @isTest
  static void testRequestRollbackSchedulesWaiterAndSetsFlags() {
    Account primary = newConfirmedPrimary('Primary Req');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'Req Secondary',
      'OLD_REQ'
    );
    Id secondaryId = log.SourceAccount__c;

    // stopTest() で待機ジョブが発火するため、非同期は回さずに検証する。
    String message = ChatterMigrationRollbackController.requestRollback(log.Id);

    Assert.isTrue(
      String.isNotBlank(message),
      '利用者に見せるメッセージを返すこと'
    );
    Assert.isTrue(
      message.contains('受け付けました'),
      '受付できたことが伝わる文言であること: 実際=' + message
    );
    Assert.isTrue(
      ChatterMigrationRollbackWaiter.isPending(),
      '待機ジョブが登録されること'
    );
    Assert.isTrue(
      reload(secondaryId).ChatterRollbackInProgress__c,
      '移行元にロールバック実行中フラグが立つこと（移行側に拾わせない）'
    );
    Assert.isTrue(
      reload(primary.Id).ChatterRollbackInProgress__c,
      '移行先にもフラグが立つこと'
    );

    ChatterMigrationRollbackWaiter.cancelForLog(log.Id);
  }

  // ------------------------------------------------------------------
  // 実行要求: 実行できない状態では登録しない
  // ------------------------------------------------------------------

  @isTest
  static void testRequestRollbackThrowsWhenBlocked() {
    Account primary = newConfirmedPrimary('Primary ReqBlock');
    FeedItem newFi = new FeedItem(
      ParentId = primary.Id,
      Body = '移行元不明の投稿',
      Type = 'TextPost'
    );
    insert newFi;
    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'OLD_REQBLOCK',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = null,
      TargetAccount__c = primary.Id,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Boolean threw = false;
    Test.startTest();
    try {
      ChatterMigrationRollbackController.requestRollback(log.Id);
    } catch (AuraHandledException e) {
      threw = true;
    }
    Test.stopTest();

    Assert.isTrue(
      threw,
      '実行できない状態では AuraHandledException を投げること（内部例外は見せない）'
    );
    Assert.isFalse(
      ChatterMigrationRollbackWaiter.isPending(),
      '**投げただけでなく、待機ジョブを登録していないこと**'
    );
    Assert.isFalse(
      reload(primary.Id).ChatterRollbackInProgress__c,
      'フラグも立てていないこと'
    );
  }

  @isTest
  static void testRequestRollbackWithNullLogIdThrows() {
    Boolean threw = false;
    Test.startTest();
    try {
      ChatterMigrationRollbackController.requestRollback(null);
    } catch (AuraHandledException e) {
      threw = true;
    }
    Test.stopTest();

    Assert.isTrue(threw, 'ログ未指定でも例外にして登録しないこと');
    Assert.isFalse(
      ChatterMigrationRollbackWaiter.isPending(),
      '待機ジョブを登録していないこと'
    );
  }

  @isTest
  static void testRequestRollbackThrowsWhenNoPermission() {
    Account primary = newConfirmedPrimary('Primary ReqNoPerm');
    ChatterMigrationLog__c log = newMigratedPair(
      primary,
      'ReqNoPerm Secondary',
      'OLD_REQNOPERM'
    );

    ChatterMigrationRollbackController.permissionOverrideForTest = false;

    Boolean threw = false;
    Test.startTest();
    try {
      ChatterMigrationRollbackController.requestRollback(log.Id);
    } catch (AuraHandledException e) {
      threw = true;
    }
    Test.stopTest();

    Assert.isTrue(threw, '権限が無ければ実行要求を通さないこと');
    Assert.isFalse(
      reload(log.SourceAccount__c).ChatterRollbackInProgress__c,
      '権限が無いのにフラグを立てていないこと'
    );
  }

  // ------------------------------------------------------------------
  // 想定外の例外は AuraHandledException に包む
  // ------------------------------------------------------------------

  @isTest
  static void testGetPreCheckDoesNotLeakInternalError() {
    // 移行ログ以外の Id を渡す。SOQL が例外になるか0件になるかは組織側の挙動に
    // 依存するため、**どちらでも「実行可能と誤判定しない」こと**を検証する。
    Account other = newConfirmedPrimary('Primary WrongType');

    Boolean threwAura = false;
    ChatterMigrationRollbackController.PreCheck pc = null;
    Test.startTest();
    try {
      pc = ChatterMigrationRollbackController.getPreCheck(other.Id);
    } catch (AuraHandledException e) {
      threwAura = true;
    }
    Test.stopTest();

    Assert.isTrue(
      threwAura || (pc != null && !pc.canRun),
      '不正な Id で実行可能と判定してはいけない（例外にするか実行不可を返す）'
    );
  }
}
