/**
 * 1分ごとにチェーン実行されるスケジュールジョブ。
 * ImagePostRequired__c = true かつ ChatterId__c が設定済み かつ
 * ImageOverflow__c = false の Event を対象に、
 * 未投稿の画像ファイルをChatterコメントとしてまとめて投稿する。
 */
public class ChatterImageQueueProcessor implements Schedulable {
  // スケジュールジョブの名前（重複登録防止に使用）
  private static final String JOB_NAME = 'ChatterImageQueueProcessor';

  // 対象とする画像ファイルの拡張子
  private static final Set<String> IMAGE_EXTENSIONS = new Set<String>{
    'png',
    'jpg',
    'jpeg',
    'gif',
    'bmp',
    'svg'
  };

  /**
   * 投稿失敗時の自動再試行の上限。
   *
   * 【なぜ上限が必要か】
   *  失敗した画像を再試行させる（＝ImagePostRequired__c を下ろさない）だけにすると、
   *  恒久的に失敗する行動が1分ごとの処理枠（LIMIT 50）を占有し続け、
   *  **他の行動の画像がいつまでも投稿されなくなる。**
   *  R2 の ChatterMigrationAttemptCount__c と同じ理由・同じ形にしている。
   */
  @TestVisible
  private static final Integer MAX_POST_ATTEMPTS = 3;

  /**
   * テスト専用: 投稿の成否の差し替え。
   *
   * **ConnectApi.ChatterFeeds.postCommentToFeedElement はテストコンテキストでは
   * 必ず例外になる。**そのため差し替えが無いと「投稿が成功したときの分岐」を
   * 一度も検証できない（従来はここが原因で、失敗した状態を「正常系」として
   * 固定したテストになっていた）。
   * true = 成功したことにする / false = 失敗したことにする / null = 実際に呼ぶ。
   * Test.isRunningTest() で守っているので本番の挙動には影響しない。
   */
  @TestVisible
  private static Boolean postResultOverrideForTest = null;

  /**
   * スケジュールジョブのメイン処理。
   * @param sc SchedulableContext
   */
  public void execute(SchedulableContext sc) {
    // ============================================================
    // Step1: 処理対象の Event を取得する
    // IsImagePostTarget__c = true は以下の数式で判定：
    //   AND(ImagePostRequired__c, NOT(ISBLANK(ChatterId__c)), NOT(ImageOverflow__c))
    // 1回の実行で最大50件まで処理する
    // ============================================================
    // 試行回数が上限に達した行動は対象から外す。
    // **null は「まだ1度も失敗していない」なので必ず含める。**
    // SOQL の比較は null を除外するため、明示的に OR で拾う（R2 の A-40 と同じ罠）。
    Integer maxAttempts = MAX_POST_ATTEMPTS;
    List<Event> events = [
      SELECT
        Id,
        ChatterId__c,
        PostedImageIds__c,
        ImagePostAttemptCount__c,
        ImagePostError__c
      FROM Event
      WHERE
        IsImagePostTarget__c = TRUE
        AND (ImagePostAttemptCount__c = NULL
        OR ImagePostAttemptCount__c < :maxAttempts)
      ORDER BY LastModifiedDate ASC
      LIMIT 50
    ];

    if (!events.isEmpty()) {
      for (Event evt : events) {
        // ============================================================
        // Step2: Event に紐づく全ファイルを取得する
        // ContentDocumentLink から LinkedEntityId が Event Id のものを取得
        // ============================================================
        List<ContentDocumentLink> cdls = [
          SELECT ContentDocumentId
          FROM ContentDocumentLink
          WHERE LinkedEntityId = :evt.Id
        ];

        // ファイルが1つもなければフラグを下ろして次のEventへ
        if (cdls.isEmpty()) {
          evt.ImagePostRequired__c = false;
          continue;
        }

        // ContentDocumentId のセットを作成
        Set<Id> docIds = new Set<Id>();
        for (ContentDocumentLink cdl : cdls) {
          docIds.add(cdl.ContentDocumentId);
        }

        // ============================================================
        // Step3: 画像ファイルのみに絞り込む
        // FileExtension が対象拡張子に含まれるものだけを取得
        // ============================================================
        List<ContentDocument> imageDocs = [
          SELECT Id
          FROM ContentDocument
          WHERE Id IN :docIds AND FileExtension IN :IMAGE_EXTENSIONS
        ];

        // 画像ファイルがなければフラグを下ろして次のEventへ
        if (imageDocs.isEmpty()) {
          evt.ImagePostRequired__c = false;
          continue;
        }

        // ============================================================
        // Step4: 投稿済みIDを除外し、未投稿の画像を抽出する
        // PostedImageIds__c にカンマ区切りで格納済みのIDを除外
        // ============================================================
        Set<String> postedIds = new Set<String>();
        if (String.isNotBlank(evt.PostedImageIds__c)) {
          postedIds.addAll(evt.PostedImageIds__c.split(','));
        }

        List<ContentDocument> unpostedDocs = new List<ContentDocument>();
        for (ContentDocument doc : imageDocs) {
          if (!postedIds.contains(String.valueOf(doc.Id))) {
            unpostedDocs.add(doc);
          }
        }

        // 未投稿の画像がなければフラグを下ろして次のEventへ
        if (unpostedDocs.isEmpty()) {
          evt.ImagePostRequired__c = false;
          continue;
        }

        // ============================================================
        // Step5: 投稿可能な枚数を判定する
        // PostedImageIds__c（テキスト255文字）に収まる枚数のみ投稿する
        // 収まらない画像がある場合は ImageOverflow__c をONにする
        // ============================================================
        String currentPosted = String.isBlank(evt.PostedImageIds__c)
          ? ''
          : evt.PostedImageIds__c;
        Integer estimatedLength = currentPosted.length();
        Boolean overflow = false;

        List<ContentDocument> docsToPost = new List<ContentDocument>();
        for (ContentDocument doc : unpostedDocs) {
          // カンマ(1文字) + ContentDocumentId(18文字) = 19文字追加
          // 最初の1件目はカンマなしなので18文字
          Integer addLength = (estimatedLength == 0 ? 0 : 1) + 18;
          if (estimatedLength + addLength > 255) {
            // これ以上追加すると文字数超過 → オーバーフローフラグをON
            overflow = true;
            break;
          }
          docsToPost.add(doc);
          estimatedLength += addLength;
        }

        // 投稿可能な画像がなければフラグ更新のみで次のEventへ
        if (docsToPost.isEmpty()) {
          evt.ImagePostRequired__c = false;
          if (overflow) {
            evt.ImageOverflow__c = true;
          }
          continue;
        }

        // ============================================================
        // Step6: ConnectApi で1つのコメントにまとめて画像を投稿する
        // テキストセグメント（枚数表示）+ 画像セグメント（各画像）で構成
        // ============================================================
        ConnectApi.CommentInput commentInput = new ConnectApi.CommentInput();
        ConnectApi.MessageBodyInput messageBody = new ConnectApi.MessageBodyInput();
        messageBody.messageSegments = new List<ConnectApi.MessageSegmentInput>();

        // テキスト部分：「画像が添付されました（N枚）」
        ConnectApi.TextSegmentInput textSegment = new ConnectApi.TextSegmentInput();
        textSegment.text =
          '画像が添付されました（' +
          docsToPost.size() +
          '枚）\n';
        messageBody.messageSegments.add(textSegment);

        // 各画像をインライン画像セグメントとして追加
        for (ContentDocument doc : docsToPost) {
          ConnectApi.InlineImageSegmentInput imageSegment = new ConnectApi.InlineImageSegmentInput();
          imageSegment.fileId = doc.Id;
          messageBody.messageSegments.add(imageSegment);
        }
        // **ここで postedIds に追加してはいけない。**
        // 従来は投稿の前に追加していたため、投稿が失敗しても
        // PostedImageIds__c に「投稿済み」として保存され、
        // その画像が二度と再投稿されなかった（画像が永久に失われる経路）。
        // 追加は Step7 が成功した後だけ行う。

        commentInput.body = messageBody;

        // ============================================================
        // Step7: Chatterコメントを投稿する
        // ChatterId__c（FeedItem Id）に対してコメントを投稿
        // エラーが発生してもログ出力のみで他のEventの処理は継続する
        // ============================================================
        String failure = postComment(evt.ChatterId__c, commentInput);

        // ============================================================
        // Step8: 投稿の成否に応じて Event を更新する
        //
        // **成否と PostedImageIds__c の内容を必ず一致させる。**
        // 成功: 投稿済みIDを保存し、フラグ・試行回数・エラーを片付ける
        // 失敗: 投稿済みにせず、フラグも下ろさず、次回リトライさせる
        // ============================================================
        if (failure == null) {
          // --- 成功 ---
          for (ContentDocument doc : docsToPost) {
            postedIds.add(String.valueOf(doc.Id));
          }
          evt.PostedImageIds__c = String.join(new List<String>(postedIds), ',');
          evt.ImagePostRequired__c = false;
          evt.ImagePostAttemptCount__c = 0;
          evt.ImagePostError__c = null;
          if (overflow) {
            evt.ImageOverflow__c = true;
          }
        } else {
          // --- 失敗 ---
          // PostedImageIds__c は触らない。ImageOverflow__c も触らない
          // （投稿できていないので枚数の判定をやり直す必要がある）。
          Integer attempts =
            (evt.ImagePostAttemptCount__c == null
              ? 0
              : evt.ImagePostAttemptCount__c.intValue()) + 1;
          evt.ImagePostAttemptCount__c = attempts;
          evt.ImagePostError__c = failure.abbreviate(255);

          if (attempts >= MAX_POST_ATTEMPTS) {
            // 上限。ここで下ろさないと処理枠を占有し続ける。
            // ImagePostError__c に理由が残るので沈黙はしない。
            evt.ImagePostRequired__c = false;
            System.debug(
              LoggingLevel.ERROR,
              '=== 画像投稿を打ち切り EventId=' +
                evt.Id +
                ' 試行' +
                attempts +
                '回 理由=' +
                failure +
                ' ==='
            );
          } else {
            // 次回リトライさせる（ImagePostRequired__c は true のまま）
            System.debug(
              LoggingLevel.WARN,
              '画像投稿に失敗 EventId=' +
                evt.Id +
                ' 試行' +
                attempts +
                '回 → 次回再試行: ' +
                failure
            );
          }
        }
      }

      // 全Eventの変更を一括更新。
      // **部分許容にする。**一括ロールバックだと、1件の更新失敗で
      // 他49件の PostedImageIds__c と試行回数がすべて巻き戻り、
      // 同じ画像の重複投稿と無限リトライを招く。
      List<Database.SaveResult> updateResults = Database.update(events, false);
      for (Integer i = 0; i < updateResults.size(); i++) {
        if (!updateResults[i].isSuccess()) {
          System.debug(
            LoggingLevel.ERROR,
            '=== 行動の更新に失敗 EventId=' +
              events[i].Id +
              ': ' +
              updateResults[i].getErrors()[0].getMessage() +
              ' ==='
          );
        }
      }
    }

    // ============================================================
    // Step9: 次回ジョブをスケジュールする（1分後）
    // チェーン方式で永続的に実行し続ける
    // ============================================================
    scheduleNext();
  }

  /**
   * Chatterコメントを投稿する。
   *
   * @return 成功したら null、失敗したら理由の文字列
   *
   * 【切り出した理由】
   *  ConnectApi はテストコンテキストで必ず例外になるため、
   *  差し替えないと「成功したときの分岐」を検証できない。
   *  戻り値を例外ではなく文字列にしているのは、呼び出し側で
   *  成否によって Event の更新内容を分けるため。
   */
  @TestVisible
  private static String postComment(
    Id feedItemId,
    ConnectApi.CommentInput commentInput
  ) {
    if (Test.isRunningTest() && postResultOverrideForTest != null) {
      return postResultOverrideForTest == true ? null : 'テスト用の強制失敗';
    }
    try {
      ConnectApi.ChatterFeeds.postCommentToFeedElement(
        null,
        feedItemId,
        commentInput,
        null
      );
      return null;
    } catch (Exception e) {
      // **握りつぶさない。**理由を呼び出し側に返し、
      // ImagePostError__c に記録させる。
      return e.getTypeName() + ': ' + e.getMessage();
    }
  }

  /**
   * 1分後に次のジョブをスケジュールする。
   * 既存の同名ジョブがあれば削除してから新規作成する。
   * 初回起動時にも使用する（Execute Anonymous から呼び出す）。
   */
  public static void scheduleNext() {
    // 既存の同名ジョブを削除（重複防止）
    List<CronTrigger> existing = [
      SELECT Id
      FROM CronTrigger
      WHERE CronJobDetail.Name = :JOB_NAME
    ];
    for (CronTrigger ct : existing) {
      System.abortJob(ct.Id);
    }

    // 1分後の実行時刻（秒・分）を算出してCron式を生成
    // 時・日・月はワイルドカード、年は省略する。
    // これにより、正常時は次回の「該当分」＝約1分後に発火して1分間隔を維持しつつ、
    // 処理失敗でscheduleNext()に到達できなかった場合でも、残った繰り返しトリガーが
    // 約1時間後（次の毎時同分）に自動で再発火し、通常レールに復帰する。
    DateTime nextRun = DateTime.now().addMinutes(1);
    String cronExp =
      nextRun.second() +
      ' ' +
      nextRun.minute() +
      ' ' +
      '* * * ?';

    // ジョブをスケジュール登録
    System.schedule(JOB_NAME, cronExp, new ChatterImageQueueProcessor());
  }
}
