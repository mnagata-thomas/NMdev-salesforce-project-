public class ChatterUpdateFromTemplate {

    // テスト時に ConnectApi 呼び出しをスキップするためのフラグ
    @TestVisible
    private static Boolean skipConnectApi = false;

    // テスト時に生成された FeedItemInput を検証するためのリスト
    @TestVisible
    private static List<ConnectApi.FeedItemInput> capturedFeedItemInputs = new List<ConnectApi.FeedItemInput>();

    @InvocableMethod(label='Update Chatter from Template' description='テキストテンプレートの@[ID]をメンションに変換してChatter投稿を更新')
    public static void updateChatterPost(List<ChatterUpdateRequest> requests) {
        for (ChatterUpdateRequest req : requests) {

            ConnectApi.FeedItemInput feedItemInput = new ConnectApi.FeedItemInput();
            ConnectApi.MessageBodyInput messageBodyInput = new ConnectApi.MessageBodyInput();
            messageBodyInput.messageSegments = new List<ConnectApi.MessageSegmentInput>();

            String template = req.templateBody;
            if (String.isBlank(template)) {
                continue;
            }

            String remaining = template;

            while (remaining.length() > 0) {
                Integer mentionStart = remaining.indexOf('@[');

                if (mentionStart == -1) {
                    ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                    textSeg.text = remaining;
                    messageBodyInput.messageSegments.add(textSeg);
                    break;
                }

                if (mentionStart > 0) {
                    ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                    textSeg.text = remaining.substring(0, mentionStart);
                    messageBodyInput.messageSegments.add(textSeg);
                }

                Integer mentionEnd = remaining.indexOf(']', mentionStart);

                if (mentionEnd == -1) {
                    ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                    textSeg.text = remaining.substring(mentionStart);
                    messageBodyInput.messageSegments.add(textSeg);
                    break;
                }

                String mentionId = remaining.substring(mentionStart + 2, mentionEnd).trim();

                if (String.isNotBlank(mentionId)) {
                    ConnectApi.MentionSegmentInput mentionSeg = new ConnectApi.MentionSegmentInput();
                    mentionSeg.id = mentionId;
                    messageBodyInput.messageSegments.add(mentionSeg);
                }

                remaining = remaining.substring(mentionEnd + 1);
            }

            feedItemInput.body = messageBodyInput;

            if (skipConnectApi) {
                // テスト時: 実際のAPI呼び出しをスキップし、入力を記録
                capturedFeedItemInputs.add(feedItemInput);
            } else {
                ConnectApi.ChatterFeeds.updateFeedElement(
                    null,
                    req.feedItemId,
                    feedItemInput
                );
            }
        }
    }

    public class ChatterUpdateRequest {
        @InvocableVariable(label='Chatter投稿ID (FeedItemId)' required=true)
        public String feedItemId;

        @InvocableVariable(label='テンプレート本文（@[ID]含む）' required=true)
        public String templateBody;
    }
}