/**
 * EventChatterPublisherTest
 *
 * EventChatterPublisher の Invocable（同期）/ 解析ロジックを検証する。
 *
 * 前提:
 *  - 実行ユーザに「監査項目の設定権限（Set Audit Fields upon Record Creation）」が
 *    付与されていること（既存 ChatterMigrationStep1BatchTest と同条件）。
 *    無効環境では CreatedDate アサートが失敗するため、その場合は
 *    EventChatterPublisher.disableAuditFieldOverride = true; に差し替えること。
 */
@isTest
private class EventChatterPublisherTest {

    @TestSetup
    static void setup() {
        Account acc = new Account(Name = 'EventChatterPublisher Test Account');
        insert acc;

        List<Event> events = new List<Event>();
        for (Integer i = 0; i < 3; i++) {
            events.add(new Event(
                Subject       = 'Test Event ' + i,
                WhatId        = acc.Id,
                StartDateTime = Datetime.newInstance(2025, 1, 1 + i, 9, 0, 0),
                EndDateTime   = Datetime.newInstance(2025, 1, 1 + i, 10, 0, 0)
            ));
        }
        insert events;
    }

    // ─────────────────────────────────────────────────────────
    // 正常系：単一Eventに対してFeedItemが作成され、CreatedDateが
    // StartDateTimeに一致、Event.ChatterId__cが設定される
    // ─────────────────────────────────────────────────────────
    @isTest
    static void testPublish_SingleEvent_Success() {
        Event ev = [
            SELECT Id, StartDateTime
            FROM Event
            WHERE Subject = 'Test Event 0'
            LIMIT 1
        ];

        EventChatterPublisher.PublishRequest req = new EventChatterPublisher.PublishRequest();
        req.eventId = ev.Id;
        req.templateBody = 'こんにちは、これはテスト投稿です。';

        Test.startTest();
        EventChatterPublisher.publish(new List<EventChatterPublisher.PublishRequest>{ req });
        Test.stopTest();

        // FeedItem が作成されている
        List<FeedItem> fis = [
            SELECT Id, Body, ParentId, CreatedDate, Type
            FROM FeedItem
            WHERE ParentId = :ev.Id
        ];
        System.assertEquals(1, fis.size(), 'FeedItemが1件作成されているべき');
        System.assertEquals('こんにちは、これはテスト投稿です。', fis[0].Body);
        System.assertEquals('TextPost', fis[0].Type);
        System.assertEquals(ev.StartDateTime, fis[0].CreatedDate,
            'CreatedDateがEvent.StartDateTimeと一致するべき');

        // EventにChatterId__cが設定されている
        Event after = [
            SELECT Id, ChatterId__c
            FROM Event WHERE Id = :ev.Id
        ];
        System.assertEquals(String.valueOf(fis[0].Id), after.ChatterId__c,
            'ChatterId__cに新FeedItem.Idが格納されているべき');
    }

    // ─────────────────────────────────────────────────────────
    // メンション付き本文 → Body にメンションIDがテキストとして残る
    // （FeedMention は read-only のため DML 経路では作成されない）
    // ─────────────────────────────────────────────────────────
    @isTest
    static void testPublish_WithMention_BodyContainsMentionText() {
        Event ev = [
            SELECT Id FROM Event WHERE Subject = 'Test Event 1' LIMIT 1
        ];
        Id currentUserId = UserInfo.getUserId();

        EventChatterPublisher.PublishRequest req = new EventChatterPublisher.PublishRequest();
        req.eventId = ev.Id;
        req.templateBody = '@[' + currentUserId + '] さん、よろしくお願いします。';

        Test.startTest();
        EventChatterPublisher.publish(new List<EventChatterPublisher.PublishRequest>{ req });
        Test.stopTest();

        FeedItem fi = [
            SELECT Id, Body FROM FeedItem WHERE ParentId = :ev.Id LIMIT 1
        ];
        System.assert(fi.Body.contains('@[' + currentUserId + ']'),
            '本文にメンションプレースホルダが含まれているべき');
    }

    // ─────────────────────────────────────────────────────────
    // 複数Eventを一括処理（バルク化対応）
    // ─────────────────────────────────────────────────────────
    @isTest
    static void testPublish_MultipleEvents_Bulk() {
        List<Event> evs = [SELECT Id FROM Event];
        System.assertEquals(3, evs.size(), 'テストセットアップで3件のEvent');

        List<EventChatterPublisher.PublishRequest> reqs =
            new List<EventChatterPublisher.PublishRequest>();
        for (Event e : evs) {
            EventChatterPublisher.PublishRequest r = new EventChatterPublisher.PublishRequest();
            r.eventId = e.Id;
            r.templateBody = 'バルク投稿テスト';
            reqs.add(r);
        }

        Test.startTest();
        EventChatterPublisher.publish(reqs);
        Test.stopTest();

        Integer fiCount = [
            SELECT COUNT() FROM FeedItem WHERE ParentId IN :evs
        ];
        System.assertEquals(3, fiCount, '3件のFeedItemが作成されているべき');

        Integer linkedCount = [
            SELECT COUNT() FROM Event
            WHERE Id IN :evs AND ChatterId__c != null
        ];
        System.assertEquals(3, linkedCount, '3件のChatterId__cが設定されているべき');
    }

    // ─────────────────────────────────────────────────────────
    // 空/null リクエストは安全に終了
    // ─────────────────────────────────────────────────────────
    @isTest
    static void testPublish_NullAndEmpty_NoOp() {
        Test.startTest();
        EventChatterPublisher.publish(null);
        EventChatterPublisher.publish(new List<EventChatterPublisher.PublishRequest>());
        Test.stopTest();
        // 例外が発生しないこと、追加FeedItemが0件であることを確認
        Integer fiCount = [SELECT COUNT() FROM FeedItem];
        System.assertEquals(0, fiCount);
    }

    // ─────────────────────────────────────────────────────────
    // テンプレート解析の単体検証
    // ─────────────────────────────────────────────────────────
    @isTest
    static void testParseTemplate_PlainText() {
        EventChatterPublisher.ParsedBody p =
            EventChatterPublisher.parseTemplate('プレーンテキスト');
        System.assertEquals('プレーンテキスト', p.bodyText);
        System.assertEquals(0, p.mentionIds.size());
    }

    @isTest
    static void testParseTemplate_ValidMention() {
        Id uid = UserInfo.getUserId();
        EventChatterPublisher.ParsedBody p =
            EventChatterPublisher.parseTemplate('@[' + uid + '] さん');
        System.assertEquals('@[' + uid + '] さん', p.bodyText);
        System.assertEquals(1, p.mentionIds.size());
        System.assertEquals(uid, p.mentionIds[0]);
    }

    @isTest
    static void testParseTemplate_InvalidMention_KeptAsText() {
        EventChatterPublisher.ParsedBody p =
            EventChatterPublisher.parseTemplate('@[not-an-id] こんにちは');
        System.assertEquals('@[not-an-id] こんにちは', p.bodyText);
        System.assertEquals(0, p.mentionIds.size());
    }

    @isTest
    static void testParseTemplate_UnclosedBracket() {
        EventChatterPublisher.ParsedBody p =
            EventChatterPublisher.parseTemplate('閉じ括弧なし @[xxx');
        System.assertEquals('閉じ括弧なし @[xxx', p.bodyText);
        System.assertEquals(0, p.mentionIds.size());
    }

    @isTest
    static void testParseTemplate_BlankInput() {
        EventChatterPublisher.ParsedBody p1 = EventChatterPublisher.parseTemplate(null);
        EventChatterPublisher.ParsedBody p2 = EventChatterPublisher.parseTemplate('');
        System.assertEquals('', p1.bodyText);
        System.assertEquals('', p2.bodyText);
    }
}
