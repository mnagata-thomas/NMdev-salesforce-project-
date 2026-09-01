/**
 * ChatterImageQueueProcessorTest
 *
 * ChatterImageQueueProcessor（Schedulable）の execute() 各分岐と
 * scheduleNext() のジョブ登録／重複防止を検証する。
 *
 * 【テスト方針】
 * - Test.startTest()/stopTest() 内で Schedulable.execute を直接呼ぶ。
 * - ConnectApi.ChatterFeeds.postCommentToFeedElement はテスト（データサイロ）環境では
 *   実行できず**必ず例外になる。**
 *   **【重要・2026-09-01 修正】**従来この事実を踏まえずに
 *   testHappyPath が「PostedImageIds__c に記録される」ことをアサートしていた。
 *   すなわち**投稿が失敗した状態を「正常系」として固定していた。**
 *   本体側の「失敗しても投稿済みとして記録する」バグを、テストが仕様として
 *   守ってしまっていたことになる。
 *   現在は postResultOverrideForTest で成否を差し替え、
 *   **成功したときの分岐と失敗したときの分岐を別々に検証する。**
 * - seeAllData は使用しない。
 */
@isTest
private class ChatterImageQueueProcessorTest {
  // ============================================================
  // テストデータ作成ヘルパー
  // ============================================================

  /** Chatter投稿先となる FeedItem を1件作成し、その Id を返す。 */
  private static Id createFeedItem() {
    Account acc = new Account(Name = 'Test Account');
    insert acc;
    FeedItem fi = new FeedItem(
      ParentId = acc.Id,
      Body = 'test',
      Type = 'TextPost'
    );
    insert fi;
    return fi.Id;
  }

  /** 画像投稿対象となる Event を1件作成して返す。 */
  private static Event createTargetEvent(Id chatterId) {
    Event evt = new Event(
      FeedType__c = '畜産', // Event RT廃止: 必須項目。空だと BreedType__c の既定値「未分類」で落ちる
      ActivityReportFlag__c = false, // Opportunity_C_NextEvent2 の入口条件を外す
      Subject = 'Test Event',
      DurationInMinutes = 60,
      ActivityDateTime = System.now(),
      ChatterId__c = chatterId,
      ImagePostRequired__c = true,
      ImageOverflow__c = false
    );
    insert evt;
    return evt;
  }

  /**
   * 指定レコードにファイルを添付し、ContentDocumentId を返す。
   * @param parentId 添付先（Event）の Id
   * @param ext      拡張子（'png' なら画像、'txt' なら非画像）
   */
  private static Id attachFile(Id parentId, String ext) {
    ContentVersion cv = new ContentVersion(
      Title = 'file_' + ext,
      PathOnClient = 'file.' + ext,
      VersionData = Blob.valueOf('dummy-data')
    );
    insert cv;

    Id contentDocId = [
      SELECT ContentDocumentId
      FROM ContentVersion
      WHERE Id = :cv.Id
    ]
    .ContentDocumentId;

    insert new ContentDocumentLink(
      ContentDocumentId = contentDocId,
      LinkedEntityId = parentId,
      ShareType = 'V',
      Visibility = 'AllUsers'
    );
    return contentDocId;
  }

  /** Event を再取得する。 */
  private static Event reloadEvent(Id evtId) {
    return [
      SELECT
        Id,
        ChatterId__c,
        PostedImageIds__c,
        ImagePostRequired__c,
        ImageOverflow__c,
        ImagePostAttemptCount__c,
        ImagePostError__c
      FROM Event
      WHERE Id = :evtId
    ];
  }

  // ============================================================
  // 正常系: 画像が添付された Event を処理し、フラグが下りること
  // ============================================================
  @isTest
  static void testHappyPath_PostsImageAndClearsFlag() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId = attachFile(evt.Id, 'png');

    // **投稿が成功したことにする。**差し替えないと ConnectApi が例外になり、
    // 「成功したときの分岐」を一度も通れない。
    ChatterImageQueueProcessor.postResultOverrideForTest = true;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      '投稿が成功したら ImagePostRequired__c は false になるべき'
    );
    System.assert(
      result.PostedImageIds__c != null &&
      result.PostedImageIds__c.contains(String.valueOf(docId)),
      '投稿が成功したら ContentDocumentId が PostedImageIds__c に記録されるべき'
    );
    System.assertEquals(
      0,
      result.ImagePostAttemptCount__c,
      '成功したら試行回数は0に戻るべき'
    );
    System.assertEquals(
      null,
      result.ImagePostError__c,
      '成功したらエラーは消えるべき'
    );
  }

  // ============================================================
  // 分岐: 添付ファイルが1つも無い場合、フラグだけ下りること
  // ============================================================
  @isTest
  static void testNoFiles_ClearsFlag() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    // ファイルは添付しない

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      'ファイルが無い場合も ImagePostRequired__c は false になるべき'
    );
    System.assertEquals(
      null,
      result.PostedImageIds__c,
      '投稿が無いので PostedImageIds__c は更新されないべき'
    );
  }

  // ============================================================
  // 分岐: 画像以外のファイルのみの場合、フラグだけ下りること
  // ============================================================
  @isTest
  static void testNonImageFile_ClearsFlag() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    attachFile(evt.Id, 'txt'); // 非画像

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      '画像が無い場合も ImagePostRequired__c は false になるべき'
    );
  }

  // ============================================================
  // 分岐: 既に投稿済み（PostedImageIds__c に含まれる）の場合、再投稿しないこと
  // ============================================================
  @isTest
  static void testAlreadyPosted_ClearsFlag() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId = attachFile(evt.Id, 'png');

    // 添付済み画像を「投稿済み」として登録
    evt.PostedImageIds__c = String.valueOf(docId);
    evt.ImagePostRequired__c = true;
    update evt;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      '未投稿画像が無い場合も ImagePostRequired__c は false になるべき'
    );
  }

  // ============================================================
  // 分岐: 255文字に収まらない場合、ImageOverflow__c が立つこと
  // ============================================================
  @isTest
  static void testOverflow_SetsOverflowFlag() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    attachFile(evt.Id, 'png'); // 未投稿の画像を1枚用意

    // PostedImageIds__c を上限近く（250文字）まで埋めておく。
    // 既存IDとは一致しないダミー文字列なので、添付画像は「未投稿」のまま、
    // かつ追加すると255文字を超えるためオーバーフロー判定になる。
    evt.PostedImageIds__c = 'x'.repeat(250);
    evt.ImagePostRequired__c = true;
    evt.ImageOverflow__c = false;
    update evt;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      true,
      result.ImageOverflow__c,
      '255文字を超える場合は ImageOverflow__c が true になるべき'
    );
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      'オーバーフロー時も ImagePostRequired__c は false になるべき'
    );
  }

  // ============================================================
  // 分岐: 一部だけ投稿でき、残りがあふれた場合
  //       （投稿しつつ ImageOverflow__c も立つ Step8 経路）
  // ============================================================
  @isTest
  static void testPartialOverflow_PostsSomeAndSetsOverflow() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId1 = attachFile(evt.Id, 'png');
    Id docId2 = attachFile(evt.Id, 'png');

    // PostedImageIds__c を230文字埋めておく。
    //   1枚目: 230 + 19 = 249 (<=255) → 投稿対象
    //   2枚目: 249 + 19 = 268 (>255)  → オーバーフロー
    // これにより「一部投稿＋オーバーフロー」の Step8 経路を通す。
    evt.PostedImageIds__c = 'x'.repeat(230);
    evt.ImagePostRequired__c = true;
    evt.ImageOverflow__c = false;
    update evt;

    // オーバーフローの記録は「投稿が成功した」経路にあるので成功にする
    ChatterImageQueueProcessor.postResultOverrideForTest = true;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      true,
      result.ImageOverflow__c,
      '収まりきらない画像がある場合は ImageOverflow__c が true になるべき'
    );
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      '処理後は ImagePostRequired__c が false になるべき'
    );
    System.assert(
      result.PostedImageIds__c.contains(String.valueOf(docId1)) !=
      result.PostedImageIds__c.contains(String.valueOf(docId2)),
      '2枚のうち片方だけが投稿済みとして記録されるべき'
    );
  }

  // ============================================================
  // scheduleNext(): 既存の同名ジョブを停止して再登録できること（重複防止）
  // ============================================================
  @isTest
  static void testScheduleNext_AbortsExistingAndReschedules() {
    // 【2026-09-01 修正】環境依存を除去した。
    // 従来は先に System.schedule で同名ジョブを登録していたが、
    // **@isTest はスケジュールジョブを隔離しない**（テスト仕様書 12.4 事実7）ため、
    // 組織で実ジョブ（1分毎）が動いていると
    // 「"ChatterImageQueueProcessor" という Apex ジョブはすでに実行が
    // スケジュールされています」で落ちていた。
    // scheduleNext() 自体が「同名を abort してから登録する」設計なので、
    // 2回呼んで1本しか残らないことを見れば、事前登録は不要である。
    Test.startTest();
    ChatterImageQueueProcessor.scheduleNext(); // 1回目（既存があれば abort して登録）
    ChatterImageQueueProcessor.scheduleNext(); // 2回目（自分が登録した分を abort して再登録）

    // **判定は stopTest の前に取る。**
    // stopTest はスケジュール済みジョブを発火させ、その中で
    // scheduleNext() が再度走って CronTrigger が入れ替わる。
    Integer active = [
      SELECT COUNT()
      FROM CronTrigger
      WHERE
        CronJobDetail.Name = 'ChatterImageQueueProcessor'
        AND State != 'DELETED'
    ];
    Test.stopTest();

    System.assertEquals(
      1,
      active,
      '2回呼んでも同名ジョブは1本だけ残るべき（重複登録の防止）'
    );
  }

  // ============================================================
  // 【2026-09-01 追加】投稿失敗時の挙動
  //
  // 従来は投稿に失敗しても PostedImageIds__c に「投稿済み」として記録し、
  // ImagePostRequired__c を下ろしていた。**その画像は二度と再投稿されず、
  // System.debug しか残らないため誰にも気づかれなかった。**
  // 以下はその回帰テストである。
  // ============================================================

  /**
   * A-67: 投稿に失敗したら「投稿済み」にせず、次回リトライできる状態を保つ。
   * **このテストが落ちるときは、画像が黙って失われる状態に戻っている。**
   */
  @isTest
  static void testPostFailure_DoesNotMarkAsPostedAndRetries() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId = attachFile(evt.Id, 'png');

    ChatterImageQueueProcessor.postResultOverrideForTest = false;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    // **判定は stopTest の前に取る。**
    // execute() は最後に scheduleNext() で自分を登録するため、
    // stopTest() がそれを発火させて execute() が2回走る。
    // 試行回数は累積するので、stopTest 後に測ると 1 ではなく 2 になる。
    // （テスト仕様書 12.4 事実10 と同じ罠。本件で4回目）
    Event result = reloadEvent(evt.Id);
    Test.stopTest();

    System.assertEquals(
      true,
      result.ImagePostRequired__c,
      '**投稿に失敗したらフラグを下ろしてはいけない。**次回リトライさせる'
    );
    System.assert(
      result.PostedImageIds__c == null ||
      !result.PostedImageIds__c.contains(String.valueOf(docId)),
      '**投稿に失敗した画像を「投稿済み」として記録してはいけない。**' +
      'ここが崩れると同じ画像が二度と投稿されない'
    );
    System.assertEquals(
      1,
      result.ImagePostAttemptCount__c,
      '試行回数が1加算されるべき'
    );
    System.assert(
      String.isNotBlank(result.ImagePostError__c),
      '失敗理由が ImagePostError__c に記録されるべき（沈黙させない）'
    );
  }

  /**
   * A-68: 試行回数が上限に達したら対象から外す。
   * 外さないと、恒久的に失敗する行動が1分ごとの処理枠を占有し続け、
   * 他の行動の画像が投稿されなくなる。
   */
  @isTest
  static void testPostFailure_GivesUpAtAttemptLimit() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    attachFile(evt.Id, 'png');

    // 上限の1つ手前まで失敗している状態を作る
    evt.ImagePostAttemptCount__c =
      ChatterImageQueueProcessor.MAX_POST_ATTEMPTS - 1;
    update evt;

    ChatterImageQueueProcessor.postResultOverrideForTest = false;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    // 累積値を見るので stopTest の前に取る（A-67 と同じ理由）
    Event result = reloadEvent(evt.Id);
    Test.stopTest();

    System.assertEquals(
      ChatterImageQueueProcessor.MAX_POST_ATTEMPTS,
      result.ImagePostAttemptCount__c,
      '上限に達するまで加算されるべき'
    );
    System.assertEquals(
      false,
      result.ImagePostRequired__c,
      '上限に達したら対象から外すべき（処理枠を占有させない）'
    );
    System.assert(
      String.isNotBlank(result.ImagePostError__c),
      '打ち切っても理由は残すべき（沈黙させない）'
    );
  }

  /**
   * A-69: 試行回数が上限に達した行動は、そもそも抽出されない。
   * 「上限で下ろす」だけに頼らず、抽出側でも止まっていることを固定する。
   */
  @isTest
  static void testAttemptLimitReachedIsNotPicked() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId = attachFile(evt.Id, 'png');

    // フラグは立てたまま、試行回数だけ上限にする
    evt.ImagePostAttemptCount__c = ChatterImageQueueProcessor.MAX_POST_ATTEMPTS;
    evt.ImagePostRequired__c = true;
    update evt;

    ChatterImageQueueProcessor.postResultOverrideForTest = true;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      true,
      result.ImagePostRequired__c,
      '抽出対象外なので処理されず、フラグはそのまま残るべき'
    );
    System.assert(
      result.PostedImageIds__c == null ||
      !result.PostedImageIds__c.contains(String.valueOf(docId)),
      '処理されていないので投稿済みにはならないべき'
    );
  }

  /**
   * A-70: 一度失敗したあと成功したら、試行回数とエラーが片付くこと。
   * 復帰できないと、一時的な失敗が3回続いただけで永久に投稿されなくなる。
   */
  @isTest
  static void testPostSuccessAfterFailureClearsAttemptAndError() {
    Id chatterId = createFeedItem();
    Event evt = createTargetEvent(chatterId);
    Id docId = attachFile(evt.Id, 'png');

    evt.ImagePostAttemptCount__c = 1;
    evt.ImagePostError__c = '前回の失敗';
    update evt;

    ChatterImageQueueProcessor.postResultOverrideForTest = true;

    Test.startTest();
    new ChatterImageQueueProcessor().execute(null);
    Test.stopTest();

    Event result = reloadEvent(evt.Id);
    System.assertEquals(
      0,
      result.ImagePostAttemptCount__c,
      '成功したら試行回数は0に戻るべき'
    );
    System.assertEquals(
      null,
      result.ImagePostError__c,
      '成功したら前回のエラーは消えるべき'
    );
    System.assert(
      result.PostedImageIds__c != null &&
      result.PostedImageIds__c.contains(String.valueOf(docId)),
      '成功したら投稿済みとして記録されるべき'
    );
  }
}
