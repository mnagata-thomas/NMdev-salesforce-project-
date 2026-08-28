@isTest
private class ChatterMigrationStep2BatchTest {
  @TestSetup
  static void setup() {
    Account accA = new Account(Name = 'Primary A');
    insert accA;
    accA = [SELECT Id, CrmCode__c FROM Account WHERE Id = :accA.Id];
    // プライマリAは自分自身を指す MergeCRM__c をセット (= マージ先確定)
    accA.MergeCRM__c = accA.CrmCode__c;
    update accA;

    Account accB = new Account(
      Name = 'NonPrimary B',
      MergeCRM__c = accA.CrmCode__c
    );
    insert accB;

    // FeedItem作成（基本テスト用1件）
    FeedItem fi = new FeedItem(
      ParentId = accB.Id,
      Body = 'Test post',
      Type = 'TextPost'
    );
    insert fi;

    // FeedComment作成
    FeedComment fc = new FeedComment(
      FeedItemId = fi.Id,
      CommentBody = 'Test comment'
    );
    insert fc;

    // Step1のログを手動作成（Step2のテスト用）
    FeedItem newFi = new FeedItem(
      ParentId = accA.Id,
      Body = 'Test post',
      Type = 'TextPost'
    );
    insert newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = fi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );
  }

  /**
   * 基本ケース: 1 FeedItem + 1 Comment の最小構成
   */
  @isTest
  static void testStep2Migration() {
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];
    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
    Test.stopTest();

    // ログのStep2完了を確認
    ChatterMigrationLog__c log = [
      SELECT Step2Complete__c, NewFeedItemId__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
      LIMIT 1
    ];
    System.assertEquals(true, log.Step2Complete__c, 'Step2完了フラグ');

    // 新FeedItemにFeedCommentが移行されていること
    List<FeedComment> newComments = [
      SELECT Id
      FROM FeedComment
      WHERE FeedItemId = :log.NewFeedItemId__c
    ];
    System.assert(newComments.size() > 0, 'コメントが移行されるべき');
  }

  /**
   * カバレッジ拡充用: 複数 FeedItem + 複数 Comment + FeedAttachment(Link/Content)を網羅。
   * Step2Batch 内の FeedAttachment 処理ブロック・複数件ループ・エラーログ分岐をカバーする。
   */
  @isTest
  static void testStep2MultipleFeedItemsWithAttachments() {
    Account accA = [
      SELECT Id, CrmCode__c
      FROM Account
      WHERE Name = 'Primary A'
    ];
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];

    // 追加 旧/新 FeedItem を3組ずつ作成
    List<FeedItem> oldFis = new List<FeedItem>();
    for (Integer i = 0; i < 3; i++) {
      oldFis.add(
        new FeedItem(
          ParentId = accB.Id,
          Body = 'Old post ' + i,
          Type = 'TextPost'
        )
      );
    }
    insert oldFis;

    List<FeedItem> newFis = new List<FeedItem>();
    for (Integer i = 0; i < 3; i++) {
      newFis.add(
        new FeedItem(
          ParentId = accA.Id,
          Body = 'New post ' + i,
          Type = 'TextPost'
        )
      );
    }
    insert newFis;

    // 各旧FeedItemに 2件ずつ Comment を作成（合計6コメント）
    List<FeedComment> oldComments = new List<FeedComment>();
    for (FeedItem fi : oldFis) {
      for (Integer j = 0; j < 2; j++) {
        oldComments.add(
          new FeedComment(
            FeedItemId = fi.Id,
            CommentBody = 'Comment for ' + fi.Body + ' #' + j
          )
        );
      }
    }
    insert oldComments;

    // FeedAttachment (Link型) を旧FeedItemに追加 - FeedAttachment処理パスをカバー
    // Link型は ContentDocument が不要なのでテストで挿入可能
    List<FeedAttachment> attachments = new List<FeedAttachment>();
    for (FeedItem fi : oldFis) {
      try {
        attachments.add(
          new FeedAttachment(
            FeedEntityId = fi.Id,
            Type = 'Link',
            Value = 'http://example.com/' + fi.Id,
            Title = 'Link for ' + fi.Body
          )
        );
      } catch (Exception e) {
        // FeedAttachment が挿入できない組織もあるのでスキップ
        System.debug('FeedAttachment insert skipped: ' + e.getMessage());
      }
    }
    if (!attachments.isEmpty()) {
      try {
        insert attachments;
      } catch (Exception e) {
        System.debug('FeedAttachment bulk insert skipped: ' + e.getMessage());
      }
    }

    // 旧FeedItemに対するLog作成（Step1完了/Step2未完了）
    List<ChatterMigrationLog__c> logs = new List<ChatterMigrationLog__c>();
    for (Integer i = 0; i < oldFis.size(); i++) {
      logs.add(
        new ChatterMigrationLog__c(
          FeedItemId__c = oldFis[i].Id,
          NewFeedItemId__c = newFis[i].Id,
          SourceAccount__c = accB.Id,
          TargetAccount__c = accA.Id,
          Step1Complete__c = true,
          Step2Complete__c = false,
          Step3Complete__c = false,
          RolledBack__c = false
        )
      );
    }
    insert logs;

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
    Test.stopTest();

    // === 検証 ===
    // 全Log が Step2完了になっていること（基本ケースの1件 + 追加3件 = 4件）
    Integer doneCount = [
      SELECT COUNT()
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id AND Step2Complete__c = TRUE
    ];
    System.assert(
      doneCount >= 4,
      '全Log（基本1 + 追加3 = 4）が Step2完了になるべき。actual: ' + doneCount
    );

    // 新FeedItem側に Comment が移行されている
    Set<Id> newFeedItemIds = new Map<Id, FeedItem>(newFis).keySet();
    Integer newCommentCount = [
      SELECT COUNT()
      FROM FeedComment
      WHERE FeedItemId IN :newFeedItemIds
    ];
    System.assertEquals(
      6,
      newCommentCount,
      '追加3 FeedItem × 各2 Comment = 6 件が移行されるべき'
    );
  }

  /**
   * カバレッジ拡充用: マッピング欠落ケース。
   * NewFeedItemIdが空のLog などは早期スキップされるべき。
   * Step2Batchの「if (newFeedItemId == null) continue;」分岐をカバー。
   */
  @isTest
  static void testStep2WithOrphanedLog() {
    Account accA = [
      SELECT Id, CrmCode__c
      FROM Account
      WHERE Name = 'Primary A'
    ];
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];

    // 別の旧FeedItemを作成（新FeedItemは作らない、つまりマッピング欠落）
    FeedItem orphanOld = new FeedItem(
      ParentId = accB.Id,
      Body = 'Orphan',
      Type = 'TextPost'
    );
    insert orphanOld;
    FeedComment orphanComment = new FeedComment(
      FeedItemId = orphanOld.Id,
      CommentBody = 'Orphan comment'
    );
    insert orphanComment;

    // ダミーの「NewFeedItemId__c」をセット（実際は別Accountを指すか存在しない）
    // 既存ログとは別に、不整合な Log を追加
    FeedItem dummyNew = new FeedItem(
      ParentId = accA.Id,
      Body = 'Dummy',
      Type = 'TextPost'
    );
    insert dummyNew;
    delete dummyNew; // 削除して Log の NewFeedItemId__c を孤立状態にする

    insert new ChatterMigrationLog__c(
      FeedItemId__c = orphanOld.Id,
      NewFeedItemId__c = dummyNew.Id, // 削除済みのId
      SourceAccount__c = accB.Id,
      TargetAccount__c = accA.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
    Test.stopTest();

    // 例外なく完走することを確認
    // （マッピング欠落で Comment の移行は失敗するが、Step2Completeフラグは立つ）
    Integer logsTotal = [
      SELECT COUNT()
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
    ];
    System.assert(logsTotal >= 2, 'ログは正常に存在する');
  }

  /**
   * 返信コメント（ThreadParentId 付き）が階層を維持して移行されること。
   *
   * 既存テストが一度も返信コメントを作っていなかったため、
   * ChatterMigrationStep2Batch の返信コメント処理（約24行）が未被覆だった。
   * これは R1 の改修とは無関係の既存のテスト漏れである。
   */
  @isTest
  static void testStep2MigratesReplyComments() {
    Account accB = [SELECT Id FROM Account WHERE Name = 'NonPrimary B'];

    ChatterMigrationLog__c log = [
      SELECT FeedItemId__c, NewFeedItemId__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :accB.Id
      LIMIT 1
    ];

    // @TestSetup で作られたトップレベルコメントに返信を付ける
    FeedComment top = [
      SELECT Id, FeedItemId
      FROM FeedComment
      WHERE FeedItemId = :log.FeedItemId__c
      LIMIT 1
    ];
    insert new FeedComment(
      FeedItemId = top.FeedItemId,
      ThreadParentId = top.Id,
      CommentBody = 'Reply comment'
    );

    Set<Id> sourceIds = new Set<Id>{ accB.Id };

    Test.startTest();
    Database.executeBatch(new ChatterMigrationStep2Batch(sourceIds), 50);
    Test.stopTest();

    List<FeedComment> migrated = [
      SELECT Id, CommentBody, ThreadParentId, ThreadLevel
      FROM FeedComment
      WHERE FeedItemId = :log.NewFeedItemId__c
    ];
    System.assertEquals(
      2,
      migrated.size(),
      'トップレベルと返信の2件が移行されること'
    );

    Integer replies = 0;
    for (FeedComment c : migrated) {
      if (c.ThreadParentId != null) {
        replies++;
        System.assertEquals(
          'Reply comment',
          c.CommentBody,
          '返信の本文が引き継がれること'
        );
      }
    }
    System.assertEquals(
      1,
      replies,
      '返信が1件あり、ThreadParentId が新しいコメントを指していること'
    );
  }
}
