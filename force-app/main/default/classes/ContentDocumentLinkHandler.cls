/**
 * ContentDocumentLink作成時に呼ばれるハンドラークラス。
 * Eventに画像ファイルが添付されたとき、ImagePostRequired__c フラグをONにする。
 * 実際のChatterコメント投稿はスケジュールジョブ（ChatterImageQueueProcessor）が担当する。
 */
public class ContentDocumentLinkHandler {

    // Eventオブジェクトの KeyPrefix
    private static final String EVENT_KEY_PREFIX = '00U';

    // 対象とする画像ファイルの拡張子
    private static final Set<String> IMAGE_EXTENSIONS = new Set<String>{
        'png', 'jpg', 'jpeg', 'gif', 'bmp', 'svg'
    };

    /**
     * ContentDocumentLink の after insert で呼ばれるメインメソッド。
     * @param newLinks 新規作成された ContentDocumentLink のリスト
     */
    public static void handleAfterInsert(List<ContentDocumentLink> newLinks) {

        // ============================================================
        // Step1: Event に紐づくリンクだけを抽出する
        // LinkedEntityId の先頭3文字が '00U'（Event）であるものを対象とする
        // ============================================================
        Set<Id> eventIds = new Set<Id>();
        Set<Id> contentDocIds = new Set<Id>();

        for (ContentDocumentLink cdl : newLinks) {
            String prefix = String.valueOf(cdl.LinkedEntityId).substring(0, 3);
            if (prefix == EVENT_KEY_PREFIX) {
                eventIds.add(cdl.LinkedEntityId);
                contentDocIds.add(cdl.ContentDocumentId);
            }
        }

        // Event に紐づくリンクがなければ処理終了
        if (eventIds.isEmpty()) return;

        // ============================================================
        // Step2: アップロードされたファイルに画像が含まれるか確認する
        // ContentDocument の FileExtension が画像拡張子に該当するかチェック
        // ============================================================
        Integer imageCount = [
            SELECT COUNT()
            FROM ContentDocument
            WHERE Id IN :contentDocIds
              AND FileExtension IN :IMAGE_EXTENSIONS
        ];

        // 画像ファイルが1つもなければ処理終了
        if (imageCount == 0) return;

        // ============================================================
        // Step3: 対象の Event を取得する
        // ChatterId__c の有無は問わない（後からChatterが作成されるケースにも対応）
        // ImageOverflow__c = true の Event は対象外（枚数上限に達している）
        // ============================================================
        List<Event> events = [
            SELECT Id, ImagePostRequired__c
            FROM Event
            WHERE Id IN :eventIds
              AND ImageOverflow__c = false
        ];

        // 該当する Event がなければ処理終了
        if (events.isEmpty()) return;

        // ============================================================
        // Step4: ImagePostRequired__c フラグを ON にする
        // 実際の画像投稿はスケジュールジョブが担当するため、
        // ここではフラグを立てるだけで完了
        // ============================================================
        for (Event evt : events) {
            evt.ImagePostRequired__c = true;
        }

        update events;
    }
}