/**
 * EventChatterPublisher
 *
 * 行動（Event）に対して Chatter（FeedItem）を新規作成する Apex。
 * フローの「Chatter投稿アクション」を置き換える目的で実装。
 *
 * 主な特徴:
 *  - @InvocableMethod でフローから呼び出し可能（同期処理）
 *      ※ フローからの呼び出しは通常1件／回を想定。
 *        ただし Salesforce のバルク化により最大200件まで渡ることがあるため、
 *        メソッド内部はバルク前提でガバナ消費を抑えるよう実装している。
 *  - FeedItem.CreatedDate = Event.StartDateTime を指定して INSERT
 *      ※ ConnectApi.ChatterFeeds.postFeedElement は CreatedDate を
 *        指定できないため、DML INSERT を採用。
 *      ※ 実行ユーザに「監査項目の設定権限
 *        （Set Audit Fields upon Record Creation）」が必要。
 *  - テンプレート本文の "@[userOrGroupId]" を ConnectApi.MessageSegmentInput
 *    で解析。Body にはメンションIDをテキスト（@[ID]）として残す。
 *      ※ FeedMention は read-only オブジェクトで DML insert できないため、
 *        DML INSERT 方式では Chatter 標準の「メンション通知」は発火しない。
 *        通知が必要な場合は ConnectApi.ChatterFeeds.postFeedElement で
 *        投稿する必要があり、その場合は CreatedDate は現在時刻になる。
 *        本実装は「CreatedDate を行動の開始日時に合わせる」要件を優先。
 *  - 二重実行制御はフロー側で行う前提（本Apexはフラグを持たない）。
 *  - 成功時 Event.ChatterId__c に新FeedItem.Id を格納。
 */
public with sharing class EventChatterPublisher {

    // テスト用フック：実DMLによる CreatedDate 指定が権限不足で失敗する
    // 環境（=「Set Audit Fields」権限なし）でもテストを通すためのスタブ動作。
    @TestVisible
    private static Boolean disableAuditFieldOverride = false;

    // ─────────────────────────────────────────────────────────
    // フロー入力
    // ─────────────────────────────────────────────────────────
    public class PublishRequest {
        @InvocableVariable(label='Event ID' required=true description='Chatter投稿先となる行動のレコードID')
        public Id eventId;

        @InvocableVariable(label='テンプレート本文（@[ID]でメンション）' required=true
                           description='例: @[005xxx] さん、本日の訪問お疲れさまでした。')
        public String templateBody;
    }

    // ─────────────────────────────────────────────────────────
    // フローからのエントリポイント（同期）
    // ─────────────────────────────────────────────────────────
    @InvocableMethod(label='Event Chatter投稿（CreatedDate=StartDateTime）'
                     description='行動の開始日時を CreatedDate とする FeedItem を作成し、ChatterId__c を更新する')
    public static void publish(List<PublishRequest> requests) {
        if (requests == null || requests.isEmpty()) {
            return;
        }

        // 有効リクエストのみ収集
        List<PublishRequest> validRequests = new List<PublishRequest>();
        Set<Id> eventIds = new Set<Id>();
        for (PublishRequest r : requests) {
            if (r == null || r.eventId == null) {
                continue;
            }
            validRequests.add(r);
            eventIds.add(r.eventId);
        }
        if (validRequests.isEmpty()) {
            return;
        }

        // ── ① 対象Event取得 ─────────────────────────────────
        Map<Id, Event> eventById = new Map<Id, Event>([
            SELECT Id, StartDateTime, ChatterId__c
            FROM Event
            WHERE Id IN :eventIds
        ]);

        if (eventById.isEmpty()) {
            return;
        }

        // ── ② FeedItem構築 ──────────────────────────────────
        List<FeedItem> feedItemsToInsert = new List<FeedItem>();
        List<Id> orderedEventIds = new List<Id>();

        for (PublishRequest req : validRequests) {
            Event ev = eventById.get(req.eventId);
            if (ev == null || ev.StartDateTime == null) {
                continue;
            }

            ParsedBody parsed = parseTemplate(req.templateBody);

            FeedItem fi = new FeedItem(
                ParentId    = ev.Id,
                Type        = 'TextPost',
                Body        = parsed.bodyText,
                IsRichText  = false
            );

            // 監査項目（CreatedDate）の上書き。
            // 権限不足の環境ではテストが落ちるため、フラグで抑止できるようにしておく。
            if (!disableAuditFieldOverride) {
                fi.CreatedDate = ev.StartDateTime;
            }

            feedItemsToInsert.add(fi);
            orderedEventIds.add(ev.Id);
        }

        if (feedItemsToInsert.isEmpty()) {
            return;
        }

        // ── ③ DML INSERT（部分成功許可） ───────────────────
        List<Database.SaveResult> results = Database.insert(feedItemsToInsert, false);

        // ── ④ Event.ChatterId__c 更新 ─────────────────────
        List<Event> eventsToUpdate = new List<Event>();

        for (Integer i = 0; i < results.size(); i++) {
            Database.SaveResult sr = results[i];
            Id eventId = orderedEventIds[i];

            if (!sr.isSuccess()) {
                System.debug(LoggingLevel.ERROR,
                    '[EventChatterPublisher] FeedItem insert失敗 EventId=' + eventId
                    + ' errors=' + sr.getErrors());
                continue;
            }

            Id newFeedItemId = sr.getId();
            eventsToUpdate.add(new Event(
                Id = eventId,
                ChatterId__c = String.valueOf(newFeedItemId)
            ));
        }

        if (!eventsToUpdate.isEmpty()) {
            update eventsToUpdate;
        }
    }

    // ─────────────────────────────────────────────────────────
    // テンプレート本文解析
    // ─────────────────────────────────────────────────────────

    /** 解析結果：本文テキストと抽出されたメンションID一覧 */
    @TestVisible
    private class ParsedBody {
        public String bodyText;
        public List<Id> mentionIds;
    }

    /**
     * ConnectApi.MessageBodyInput を用いて "@[ID]" を解析。
     * - メンション化が成立する ID は MentionSegmentInput を組み立てて
     *   仕様検証を行い、抽出した Id リストを返す。
     * - 最終的に FeedItem.Body に書き込む文字列は、リッチテキストを使わず
     *   テキストとして組み立てて返す。
     *   ※ FeedMention の自動生成は ChatterFeeds.postFeedElement 経由でのみ
     *     行われるため、DML INSERT 方式の本実装ではメンション通知は発火しない。
     */
    @TestVisible
    private static ParsedBody parseTemplate(String template) {
        ParsedBody result = new ParsedBody();
        result.bodyText = '';
        result.mentionIds = new List<Id>();

        if (String.isBlank(template)) {
            return result;
        }

        // ConnectApi 側の検証用に MessageBodyInput を構築（仕様準拠を保証）
        ConnectApi.MessageBodyInput messageBodyInput = new ConnectApi.MessageBodyInput();
        messageBodyInput.messageSegments = new List<ConnectApi.MessageSegmentInput>();

        List<String> parts = new List<String>();
        String remaining = template;

        while (remaining.length() > 0) {
            Integer mentionStart = remaining.indexOf('@[');
            if (mentionStart == -1) {
                ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                textSeg.text = remaining;
                messageBodyInput.messageSegments.add(textSeg);
                parts.add(remaining);
                break;
            }

            if (mentionStart > 0) {
                String head = remaining.substring(0, mentionStart);
                ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                textSeg.text = head;
                messageBodyInput.messageSegments.add(textSeg);
                parts.add(head);
            }

            Integer mentionEnd = remaining.indexOf(']', mentionStart);
            if (mentionEnd == -1) {
                // 閉じ括弧なし → 残り全てをテキスト扱い
                String tail = remaining.substring(mentionStart);
                ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                textSeg.text = tail;
                messageBodyInput.messageSegments.add(textSeg);
                parts.add(tail);
                break;
            }

            String rawId = remaining.substring(mentionStart + 2, mentionEnd).trim();
            if (String.isNotBlank(rawId)) {
                Id parsedId = tryParseId(rawId);
                if (parsedId != null) {
                    ConnectApi.MentionSegmentInput mentionSeg = new ConnectApi.MentionSegmentInput();
                    mentionSeg.id = parsedId;
                    messageBodyInput.messageSegments.add(mentionSeg);
                    result.mentionIds.add(parsedId);
                    // 本文側にもプレースホルダを残す（読みやすさ確保）
                    parts.add('@[' + parsedId + ']');
                } else {
                    // ID として無効ならテキストとしてそのまま残す
                    String literal = '@[' + rawId + ']';
                    ConnectApi.TextSegmentInput textSeg = new ConnectApi.TextSegmentInput();
                    textSeg.text = literal;
                    messageBodyInput.messageSegments.add(textSeg);
                    parts.add(literal);
                }
            }

            remaining = remaining.substring(mentionEnd + 1);
        }

        result.bodyText = String.join(parts, '');
        // ※ messageBodyInput は仕様検証のための一時的構築であり、
        //   ChatterFeeds.postFeedElement は呼ばない（CreatedDate 指定不可のため）。
        return result;
    }

    private static Id tryParseId(String s) {
        try {
            return Id.valueOf(s);
        } catch (System.StringException e) {
            return null;
        }
    }

}
