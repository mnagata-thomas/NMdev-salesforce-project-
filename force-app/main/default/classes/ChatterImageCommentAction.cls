public class ChatterImageCommentAction {

    @InvocableMethod(label='Chatterに画像コメント投稿' description='指定されたFeedItemに対してEventの画像をコメントとして投稿')
    public static void postImageComments(List<ImageCommentRequest> requests) {
        for (ImageCommentRequest req : requests) {
            if (String.isBlank(req.feedItemId) || String.isBlank(req.eventId)) {
                continue;
            }

            // Event に紐づく画像ファイルを取得
            List<ContentDocumentLink> cdls = [
                SELECT ContentDocumentId
                FROM ContentDocumentLink
                WHERE LinkedEntityId = :req.eventId
            ];

            if (cdls.isEmpty()) return;

            Set<Id> docIds = new Set<Id>();
            for (ContentDocumentLink cdl : cdls) {
                docIds.add(cdl.ContentDocumentId);
            }

            List<ContentDocument> imageDocs = [
                SELECT Id
                FROM ContentDocument
                WHERE Id IN :docIds
                  AND FileExtension IN ('png','jpg','jpeg','gif','bmp','svg')
            ];

            if (imageDocs.isEmpty()) return;

            // ConnectApi でコメント投稿
            ConnectApi.CommentInput commentInput = new ConnectApi.CommentInput();
            ConnectApi.MessageBodyInput messageBody = new ConnectApi.MessageBodyInput();
            messageBody.messageSegments = new List<ConnectApi.MessageSegmentInput>();

            ConnectApi.TextSegmentInput textSegment = new ConnectApi.TextSegmentInput();
            textSegment.text = '画像が添付されました（' + imageDocs.size() + '枚）\n';
            messageBody.messageSegments.add(textSegment);

            for (ContentDocument doc : imageDocs) {
                ConnectApi.InlineImageSegmentInput imageSegment
                    = new ConnectApi.InlineImageSegmentInput();
                imageSegment.fileId = doc.Id;
                messageBody.messageSegments.add(imageSegment);
            }

            commentInput.body = messageBody;

            try {
                ConnectApi.ChatterFeeds.postCommentToFeedElement(
                    null,
                    req.feedItemId,
                    commentInput,
                    null
                );
            } catch (Exception e) {
                System.debug('画像コメント投稿エラー: ' + e.getMessage());
            }
        }
    }

    public class ImageCommentRequest {
        @InvocableVariable(label='FeedItem Id' required=true)
        public String feedItemId;

        @InvocableVariable(label='Event Id' required=true)
        public String eventId;
    }
}