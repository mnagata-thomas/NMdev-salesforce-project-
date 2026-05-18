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
        'png', 'jpg', 'jpeg', 'gif', 'bmp', 'svg'
    };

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
        List<Event> events = [
            SELECT Id, ChatterId__c, PostedImageIds__c
            FROM Event
            WHERE IsImagePostTarget__c = true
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
                    WHERE Id IN :docIds
                      AND FileExtension IN :IMAGE_EXTENSIONS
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
                    ? '' : evt.PostedImageIds__c;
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
                textSegment.text = '画像が添付されました（' + docsToPost.size() + '枚）\n';
                messageBody.messageSegments.add(textSegment);

                // 各画像をインライン画像セグメントとして追加
                for (ContentDocument doc : docsToPost) {
                    ConnectApi.InlineImageSegmentInput imageSegment
                        = new ConnectApi.InlineImageSegmentInput();
                    imageSegment.fileId = doc.Id;
                    messageBody.messageSegments.add(imageSegment);

                    // 投稿済みIDセットに追加（後でPostedImageIds__cに保存）
                    postedIds.add(String.valueOf(doc.Id));
                }

                commentInput.body = messageBody;

                // ============================================================
                // Step7: Chatterコメントを投稿する
                // ChatterId__c（FeedItem Id）に対してコメントを投稿
                // エラーが発生してもログ出力のみで他のEventの処理は継続する
                // ============================================================
                try {
                    ConnectApi.ChatterFeeds.postCommentToFeedElement(
                        null,
                        evt.ChatterId__c,
                        commentInput,
                        null
                    );
                } catch (Exception e) {
                    System.debug('Chatterコメント投稿エラー EventId=' + evt.Id
                        + ': ' + e.getMessage());
                }

                // ============================================================
                // Step8: Event を更新する
                // PostedImageIds__c に投稿済みIDを保存（重複投稿防止用）
                // ImagePostRequired__c を false に戻す
                // オーバーフローが発生した場合は ImageOverflow__c を true にする
                // ============================================================
                evt.PostedImageIds__c = String.join(new List<String>(postedIds), ',');
                evt.ImagePostRequired__c = false;
                if (overflow) {
                    evt.ImageOverflow__c = true;
                }
            }

            // 全Eventの変更を一括更新
            update events;
        }

        // ============================================================
        // Step9: 次回ジョブをスケジュールする（1分後）
        // チェーン方式で永続的に実行し続ける
        // ============================================================
        scheduleNext();
    }

    /**
     * 1分後に次のジョブをスケジュールする。
     * 既存の同名ジョブがあれば削除してから新規作成する。
     * 初回起動時にも使用する（Execute Anonymous から呼び出す）。
     */
    public static void scheduleNext() {
        // 既存の同名ジョブを削除（重複防止）
        List<CronTrigger> existing = [
            SELECT Id FROM CronTrigger
            WHERE CronJobDetail.Name = :JOB_NAME
        ];
        for (CronTrigger ct : existing) {
            System.abortJob(ct.Id);
        }

        // 1分後の実行時刻を算出してCron式を生成
        DateTime nextRun = DateTime.now().addMinutes(1);
        String cronExp = nextRun.second() + ' '
            + nextRun.minute() + ' '
            + nextRun.hour() + ' '
            + nextRun.day() + ' '
            + nextRun.month() + ' ? '
            + nextRun.year();

        // ジョブをスケジュール登録
        System.schedule(JOB_NAME, cronExp, new ChatterImageQueueProcessor());
    }
}