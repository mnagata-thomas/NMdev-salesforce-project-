@IsTest
private class ChatterUpdateFromTemplateTest {

    /**
     * テキストのみ（メンションなし）
     */
    @IsTest
    static void testPlainTextOnly() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000001';
        req.templateBody = 'これはテストメッセージです。';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        // FeedItemInput が1件キャプチャされていること
        System.assertEquals(1, ChatterUpdateFromTemplate.capturedFeedItemInputs.size());

        List<ConnectApi.MessageSegmentInput> segments =
            ChatterUpdateFromTemplate.capturedFeedItemInputs[0].body.messageSegments;

        // テキストセグメントが1つだけ
        System.assertEquals(1, segments.size());
        System.assert(segments[0] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals('これはテストメッセージです。', ((ConnectApi.TextSegmentInput) segments[0]).text);
    }

    /**
     * メンション1件を含むテンプレート
     */
    @IsTest
    static void testSingleMention() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        String userId = '005000000000001';

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000002';
        req.templateBody = 'こんにちは @[' + userId + '] さん、確認お願いします。';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        List<ConnectApi.MessageSegmentInput> segments =
            ChatterUpdateFromTemplate.capturedFeedItemInputs[0].body.messageSegments;

        // テキスト → メンション → テキスト の3セグメント
        System.assertEquals(3, segments.size());

        System.assert(segments[0] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals('こんにちは ', ((ConnectApi.TextSegmentInput) segments[0]).text);

        System.assert(segments[1] instanceof ConnectApi.MentionSegmentInput);
        System.assertEquals(userId, ((ConnectApi.MentionSegmentInput) segments[1]).id);

        System.assert(segments[2] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals(' さん、確認お願いします。', ((ConnectApi.TextSegmentInput) segments[2]).text);
    }

    /**
     * 複数メンションを含むテンプレート
     */
    @IsTest
    static void testMultipleMentions() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        String userId1 = '005000000000001';
        String userId2 = '005000000000002';

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000003';
        req.templateBody = '@[' + userId1 + '] と @[' + userId2 + '] へ連絡';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        List<ConnectApi.MessageSegmentInput> segments =
            ChatterUpdateFromTemplate.capturedFeedItemInputs[0].body.messageSegments;

        // メンション → テキスト → メンション → テキスト の4セグメント
        System.assertEquals(4, segments.size());

        System.assert(segments[0] instanceof ConnectApi.MentionSegmentInput);
        System.assertEquals(userId1, ((ConnectApi.MentionSegmentInput) segments[0]).id);

        System.assert(segments[1] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals(' と ', ((ConnectApi.TextSegmentInput) segments[1]).text);

        System.assert(segments[2] instanceof ConnectApi.MentionSegmentInput);
        System.assertEquals(userId2, ((ConnectApi.MentionSegmentInput) segments[2]).id);

        System.assert(segments[3] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals(' へ連絡', ((ConnectApi.TextSegmentInput) segments[3]).text);
    }

    /**
     * テンプレートが空白の場合（スキップされる）
     */
    @IsTest
    static void testBlankTemplate() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000004';
        req.templateBody = '';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        // 空白テンプレートはスキップされるので、キャプチャなし
        System.assertEquals(0, ChatterUpdateFromTemplate.capturedFeedItemInputs.size());
    }

    /**
     * null テンプレートの場合（スキップされる）
     */
    @IsTest
    static void testNullTemplate() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000005';
        req.templateBody = null;

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        System.assertEquals(0, ChatterUpdateFromTemplate.capturedFeedItemInputs.size());
    }

    /**
     * 閉じ括弧 ] がない不正パターン
     */
    @IsTest
    static void testUnclosedBracket() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000006';
        req.templateBody = 'メンション @[005000000000001 閉じ忘れ';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        List<ConnectApi.MessageSegmentInput> segments =
            ChatterUpdateFromTemplate.capturedFeedItemInputs[0].body.messageSegments;

        // テキスト「メンション 」 + テキスト「@[005000000000001 閉じ忘れ」の2セグメント
        System.assertEquals(2, segments.size());
        System.assert(segments[0] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals('メンション ', ((ConnectApi.TextSegmentInput) segments[0]).text);

        System.assert(segments[1] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals('@[005000000000001 閉じ忘れ', ((ConnectApi.TextSegmentInput) segments[1]).text);
    }

    /**
     * メンションIDが先頭にあるパターン
     */
    @IsTest
    static void testMentionAtStart() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        String userId = '005000000000001';

        ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
        req.feedItemId = '0D5000000000007';
        req.templateBody = '@[' + userId + ']お疲れ様です。';

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>{ req });
        Test.stopTest();

        List<ConnectApi.MessageSegmentInput> segments =
            ChatterUpdateFromTemplate.capturedFeedItemInputs[0].body.messageSegments;

        // メンション → テキスト の2セグメント
        System.assertEquals(2, segments.size());
        System.assert(segments[0] instanceof ConnectApi.MentionSegmentInput);
        System.assertEquals(userId, ((ConnectApi.MentionSegmentInput) segments[0]).id);

        System.assert(segments[1] instanceof ConnectApi.TextSegmentInput);
        System.assertEquals('お疲れ様です。', ((ConnectApi.TextSegmentInput) segments[1]).text);
    }

    /**
     * 複数リクエストの一括処理
     */
    @IsTest
    static void testBulkRequests() {
        ChatterUpdateFromTemplate.skipConnectApi = true;
        ChatterUpdateFromTemplate.capturedFeedItemInputs.clear();

        List<ChatterUpdateFromTemplate.ChatterUpdateRequest> requests =
            new List<ChatterUpdateFromTemplate.ChatterUpdateRequest>();

        for (Integer i = 0; i < 5; i++) {
            ChatterUpdateFromTemplate.ChatterUpdateRequest req = new ChatterUpdateFromTemplate.ChatterUpdateRequest();
            req.feedItemId = '0D500000000000' + i;
            req.templateBody = 'メッセージ ' + i + ' @[00500000000000' + i + '] 宛';
            requests.add(req);
        }

        Test.startTest();
        ChatterUpdateFromTemplate.updateChatterPost(requests);
        Test.stopTest();

        System.assertEquals(5, ChatterUpdateFromTemplate.capturedFeedItemInputs.size());
    }
}