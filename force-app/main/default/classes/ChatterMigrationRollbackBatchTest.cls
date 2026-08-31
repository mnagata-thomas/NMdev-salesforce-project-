/**
 * ChatterMigrationRollbackBatchTest
 *
 * ロールバック（Chatter移行の巻き戻し）のテスト。
 *
 * 【検証観点】
 *  1. Step3完了済み  : 投稿・コメント階層・Event が移行元取引先に復元される
 *  2. Step3未完了     : 新FeedItemを削除するだけで、Event は旧FeedItemId に戻る
 *  3. 取引先の後処理  : ChatterMigrated__c=false / MergeCRM__c=null /
 *                       プライマリの移行済み件数の再集計
 *  4. 冪等性          : 2回実行しても二重復元されない
 *  5. 異常系          : 復元できないログは RolledBack__c を立てず理由を残し、
 *                       新FeedItemも削除しない（データを失わない）
 *
 * 【注意】取引先名は Account_CU_ChangeName により全角変換されるため、
 *         Name ではなく CrmCode__c / MergeCRM__c の関係で取引先を特定する。
 */
@isTest
private class ChatterMigrationRollbackBatchTest {
  // ------------------------------------------------------------------
  // ヘルパー
  // ------------------------------------------------------------------

  /** プライマリ1件＋セカンダリ1件を作る */
  private static Map<String, Account> createAccounts(
    Boolean secondaryMigrated
  ) {
    Account primary = new Account(Name = 'Primary A');
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c; // マージ先確定（双方向同意）
    update primary;

    Account secondary = new Account(
      Name = 'Secondary B',
      MergeCRM__c = primary.CrmCode__c
    );
    insert secondary;

    if (secondaryMigrated) {
      secondary.ChatterMigrated__c = true; // Step3完了後の状態を再現
      update secondary;
    }

    return new Map<String, Account>{
      'primary' => primary,
      'secondary' => secondary
    };
  }

  // ------------------------------------------------------------------
  // 1. Step3完了済み → 投稿・コメント階層・Event が復元される
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackAfterStep3RestoresPostCommentsAndEvent() {
    Map<String, Account> accs = createAccounts(true);
    Id primaryId = accs.get('primary').Id;
    Id secondaryId = accs.get('secondary').Id;

    // プライマリ側に移行済みの新FeedItem
    FeedItem newFi = new FeedItem(
      ParentId = primaryId,
      Body = '移行された投稿本文',
      Type = 'TextPost'
    );
    insert newFi;

    // 新FeedItem配下のコメント（トップ + 返信）
    FeedComment topComment = new FeedComment(
      FeedItemId = newFi.Id,
      CommentBody = 'トップレベルコメント'
    );
    insert topComment;

    FeedComment reply = new FeedComment(
      FeedItemId = newFi.Id,
      CommentBody = '返信コメント',
      ThreadParentId = topComment.Id
    );
    insert reply;

    // Step1.5 で付け替え済みのEvent
    // FeedType__c は必須かつ制限付き選択リストで、既定値が
    // CASE($User.DepartmentList__c, ...) のため部署未設定ユーザーでは空になる。
    // 空だと依存選択リスト BreedType__c の既定値「未分類」が
    // INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST で落ちるため必ず明示する。
    // ActivityReportFlag__c = false は Opportunity_C_NextEvent2 の
    // 入口条件を外してフローを起動させないため。
    Event evt = new Event(
      Subject = 'TEST ROLLBACK EVENT',
      ChatterId__c = newFi.Id,
      WhatId = primaryId,
      Destination__c = primaryId,
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );
    insert evt;

    // Step3完了ログ（旧FeedItemは削除済みなので実レコードは存在しない）
    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = 'DELETED_OLD_FEEDITEM_01',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondaryId,
      TargetAccount__c = primaryId,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert log;

    Test.startTest();
    ChatterMigrationRollbackBatch.runForSourceAccounts(
      new Set<Id>{ secondaryId }
    );
    Test.stopTest();

    // --- 投稿が移行元取引先に復元されていること ---
    List<FeedItem> restored = [
      SELECT Id, ParentId, Body
      FROM FeedItem
      WHERE ParentId = :secondaryId
    ];
    System.assertEquals(
      1,
      restored.size(),
      '移行元取引先に投稿が1件復元されるべき'
    );
    System.assertEquals(
      '移行された投稿本文',
      restored[0].Body,
      '本文が引き継がれるべき'
    );

    // --- コメントが階層ごと復元されていること ---
    List<FeedComment> restoredComments = [
      SELECT Id, CommentBody, ThreadParentId, ThreadLevel
      FROM FeedComment
      WHERE FeedItemId = :restored[0].Id
      ORDER BY ThreadLevel ASC NULLS FIRST
    ];
    System.assertEquals(
      2,
      restoredComments.size(),
      'コメントが2件復元されるべき'
    );

    Boolean hasReplyWithParent = false;
    for (FeedComment c : restoredComments) {
      if (c.ThreadParentId != null)
        hasReplyWithParent = true;
    }
    System.assertEquals(
      true,
      hasReplyWithParent,
      '返信の階層構造が維持されるべき'
    );

    // --- Event が復元後のFeedItem／移行元取引先を指していること ---
    Event afterEvt = [
      SELECT ChatterId__c, WhatId, Destination__c
      FROM Event
      WHERE Subject = 'TEST ROLLBACK EVENT'
      LIMIT 1
    ];
    System.assertEquals(
      String.valueOf(restored[0].Id),
      afterEvt.ChatterId__c,
      'ChatterId__c が復元後FeedItemを指すべき'
    );
    System.assertEquals(
      secondaryId,
      afterEvt.WhatId,
      'WhatId が移行元取引先に戻るべき'
    );
    System.assertEquals(
      secondaryId,
      afterEvt.Destination__c,
      'Destination__c が移行元取引先に戻るべき'
    );

    // --- 新FeedItem（プライマリ側）が削除されていること ---
    System.assertEquals(
      0,
      [SELECT COUNT() FROM FeedItem WHERE Id = :newFi.Id],
      'プライマリ側の新FeedItemは削除されるべき'
    );

    // --- ログが更新されていること ---
    ChatterMigrationLog__c afterLog = [
      SELECT
        RolledBack__c,
        RolledBackDate__c,
        RestoredFeedItemId__c,
        RollbackError__c
      FROM ChatterMigrationLog__c
      WHERE Id = :log.Id
    ];
    System.assertEquals(
      true,
      afterLog.RolledBack__c,
      'ロールバック済みになるべき'
    );
    System.assertNotEquals(
      null,
      afterLog.RolledBackDate__c,
      'ロールバック日時が入るべき'
    );
    System.assertEquals(
      String.valueOf(restored[0].Id),
      afterLog.RestoredFeedItemId__c,
      '復元後FeedItem IDが記録されるべき'
    );
    System.assertEquals(
      null,
      afterLog.RollbackError__c,
      'エラーは記録されないべき'
    );

    // --- 取引先の後処理 ---
    Account afterSecondary = [
      SELECT ChatterMigrated__c, MergeCRM__c
      FROM Account
      WHERE Id = :secondaryId
    ];
    System.assertEquals(
      false,
      afterSecondary.ChatterMigrated__c,
      'Chatter移行完了フラグが外れるべき'
    );
    System.assertEquals(
      null,
      afterSecondary.MergeCRM__c,
      '再移行を防ぐため MergeCRM__c はクリアされるべき'
    );

    Account afterPrimary = [
      SELECT ChatterMigratedAccountNumber__c
      FROM Account
      WHERE Id = :primaryId
    ];
    Decimal migratedCount = afterPrimary.ChatterMigratedAccountNumber__c;
    System.assert(
      migratedCount != null && migratedCount == 0,
      'プライマリの移行済み件数が再集計されて0になるべき（実際: ' +
        migratedCount +
        '）'
    );
  }

  // ------------------------------------------------------------------
  // 2. Step3未完了 → 新FeedItemを消すだけ／Event は旧FeedItemId に戻る
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackBeforeStep3KeepsOldFeedItem() {
    Map<String, Account> accs = createAccounts(false);
    Id primaryId = accs.get('primary').Id;
    Id secondaryId = accs.get('secondary').Id;

    // 旧FeedItem（まだ削除されていない）
    FeedItem oldFi = new FeedItem(
      ParentId = secondaryId,
      Body = '旧投稿',
      Type = 'TextPost'
    );
    insert oldFi;

    FeedItem newFi = new FeedItem(
      ParentId = primaryId,
      Body = '旧投稿',
      Type = 'TextPost'
    );
    insert newFi;

    // FeedType__c / ActivityReportFlag__c を明示する理由は上のテストと同じ
    Event evt = new Event(
      Subject = 'TEST BEFORE STEP3',
      ChatterId__c = newFi.Id,
      WhatId = primaryId,
      Destination__c = primaryId,
      FeedType__c = '畜産',
      ActivityReportFlag__c = false,
      StartDateTime = Datetime.now(),
      EndDateTime = Datetime.now().addHours(1)
    );
    insert evt;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi.Id,
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondaryId,
      TargetAccount__c = primaryId,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = false,
      RolledBack__c = false
    );

    Test.startTest();
    ChatterMigrationRollbackBatch.runForSourceAccounts(
      new Set<Id>{ secondaryId }
    );
    Test.stopTest();

    // 旧FeedItemはそのまま1件だけ（再作成されていない）
    System.assertEquals(
      1,
      [SELECT COUNT() FROM FeedItem WHERE ParentId = :secondaryId],
      '旧FeedItemが残っている場合は再作成しないべき'
    );

    // 新FeedItemは削除
    System.assertEquals(
      0,
      [SELECT COUNT() FROM FeedItem WHERE Id = :newFi.Id],
      '新FeedItemは削除されるべき'
    );

    // Event は旧FeedItemId に戻る
    Event afterEvt = [
      SELECT ChatterId__c, WhatId
      FROM Event
      WHERE Subject = 'TEST BEFORE STEP3'
      LIMIT 1
    ];
    System.assertEquals(
      String.valueOf(oldFi.Id),
      afterEvt.ChatterId__c,
      'ChatterId__c は旧FeedItemIdに戻るべき'
    );
    System.assertEquals(
      secondaryId,
      afterEvt.WhatId,
      'WhatId が移行元取引先に戻るべき'
    );

    // 復元FeedItemは作られていないので RestoredFeedItemId__c は空
    ChatterMigrationLog__c afterLog = [
      SELECT RolledBack__c, RestoredFeedItemId__c
      FROM ChatterMigrationLog__c
      LIMIT 1
    ];
    System.assertEquals(
      true,
      afterLog.RolledBack__c,
      'ロールバック済みになるべき'
    );
    System.assertEquals(
      null,
      afterLog.RestoredFeedItemId__c,
      '再作成していないので復元後IDは空であるべき'
    );
  }

  // ------------------------------------------------------------------
  // 3. 冪等性: 2回実行しても二重復元されない
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackIsIdempotent() {
    Map<String, Account> accs = createAccounts(true);
    Id primaryId = accs.get('primary').Id;
    Id secondaryId = accs.get('secondary').Id;

    FeedItem newFi = new FeedItem(
      ParentId = primaryId,
      Body = '二重復元チェック',
      Type = 'TextPost'
    );
    insert newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = 'DELETED_OLD_FEEDITEM_02',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondaryId,
      TargetAccount__c = primaryId,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );

    Test.startTest();
    // 1回目
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forSourceAccounts(
        new Set<Id>{ secondaryId }
      ),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    Integer afterFirst = [
      SELECT COUNT()
      FROM FeedItem
      WHERE ParentId = :secondaryId
    ];
    System.assertEquals(1, afterFirst, '1回目で1件復元されるべき');

    // 2回目: 同じログをもう一度 execute に流し込み、二重復元されないことを確認する。
    // （Test.stopTest 後に非同期ジョブは動かないため、execute を直接呼ぶ）
    ChatterMigrationRollbackBatch second = ChatterMigrationRollbackBatch.forSourceAccounts(
      new Set<Id>{ secondaryId }
    );
    List<ChatterMigrationLog__c> logsAgain = [
      SELECT
        Id,
        FeedItemId__c,
        NewFeedItemId__c,
        RestoredFeedItemId__c,
        SourceAccount__c,
        TargetAccount__c,
        Step1Complete__c,
        Step2Complete__c,
        Step3Complete__c,
        RolledBack__c,
        RollbackError__c,
        RollbackAttemptCount__c
      FROM ChatterMigrationLog__c
      WHERE SourceAccount__c = :secondaryId
    ];
    second.execute(null, logsAgain);

    System.assertEquals(
      1,
      [SELECT COUNT() FROM FeedItem WHERE ParentId = :secondaryId],
      '2回目で二重復元されないべき'
    );
  }

  // ------------------------------------------------------------------
  // 4. CRMコード指定・旧シグネチャ互換の起動経路
  // ------------------------------------------------------------------

  @isTest
  static void testRollbackByCrmCodeAndLegacyConstructor() {
    Map<String, Account> accs = createAccounts(true);
    Id primaryId = accs.get('primary').Id;
    Account secondary = [
      SELECT Id, CrmCode__c
      FROM Account
      WHERE Id = :accs.get('secondary').Id
    ];

    FeedItem newFi = new FeedItem(
      ParentId = primaryId,
      Body = 'CRMコード起動',
      Type = 'TextPost'
    );
    insert newFi;

    insert new ChatterMigrationLog__c(
      FeedItemId__c = 'DELETED_OLD_FEEDITEM_03',
      NewFeedItemId__c = newFi.Id,
      SourceAccount__c = secondary.Id,
      TargetAccount__c = primaryId,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );

    // CrmCode__c が自動採番等で未設定の環境では起動経路の確認のみ行う
    Set<String> crmCodes = new Set<String>();
    if (String.isNotBlank(secondary.CrmCode__c))
      crmCodes.add(secondary.CrmCode__c);

    Test.startTest();
    if (!crmCodes.isEmpty()) {
      ChatterMigrationRollbackBatch.runForCrmCodes(crmCodes);
    } else {
      // 旧シグネチャ互換（旧FeedItem ID 指定）
      Database.executeBatch(
        new ChatterMigrationRollbackBatch(
          new Set<String>{ 'DELETED_OLD_FEEDITEM_03' }
        ),
        ChatterMigrationRollbackBatch.DEFAULT_SCOPE
      );
    }
    Test.stopTest();

    ChatterMigrationLog__c afterLog = [
      SELECT RolledBack__c
      FROM ChatterMigrationLog__c
      LIMIT 1
    ];
    System.assertEquals(
      true,
      afterLog.RolledBack__c,
      'どちらの起動経路でもロールバックされるべき'
    );
  }

  // ------------------------------------------------------------------
  // 5. 異常系: 復元できないログは未ロールバックのまま理由を残し、新FeedItemも消さない
  // ------------------------------------------------------------------

  @isTest
  static void testRestoreFailureKeepsNewFeedItemAndRecordsError() {
    Map<String, Account> accs = createAccounts(true);
    Id primaryId = accs.get('primary').Id;
    Id secondaryId = accs.get('secondary').Id;

    // 復元先（移行元取引先）が未設定 → 復元不能
    FeedItem orphanFi = new FeedItem(
      ParentId = primaryId,
      Body = '復元先不明',
      Type = 'TextPost'
    );
    insert orphanFi;

    ChatterMigrationLog__c brokenLog = new ChatterMigrationLog__c(
      FeedItemId__c = 'DELETED_OLD_FEEDITEM_04',
      NewFeedItemId__c = orphanFi.Id,
      SourceAccount__c = null, // ← 復元先が分からない
      TargetAccount__c = primaryId,
      Step1Complete__c = true,
      Step2Complete__c = true,
      Step3Complete__c = true,
      RolledBack__c = false
    );
    insert brokenLog;

    // 新FeedItemIDが空のログ（移行できていない）→ 戻すものが無いので完了扱い
    ChatterMigrationLog__c emptyLog = new ChatterMigrationLog__c(
      FeedItemId__c = 'NOT_MIGRATED_01',
      NewFeedItemId__c = null,
      SourceAccount__c = secondaryId,
      TargetAccount__c = primaryId,
      Step1Complete__c = false,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );
    insert emptyLog;

    Test.startTest();
    Database.executeBatch(
      ChatterMigrationRollbackBatch.forFeedItemIds(
        new Set<String>{ 'DELETED_OLD_FEEDITEM_04', 'NOT_MIGRATED_01' }
      ),
      ChatterMigrationRollbackBatch.DEFAULT_SCOPE
    );
    Test.stopTest();

    ChatterMigrationLog__c afterBroken = [
      SELECT RolledBack__c, RollbackError__c
      FROM ChatterMigrationLog__c
      WHERE Id = :brokenLog.Id
    ];
    System.assertEquals(
      false,
      afterBroken.RolledBack__c,
      '復元できないログはロールバック済みにしないべき'
    );
    System.assertNotEquals(
      null,
      afterBroken.RollbackError__c,
      '失敗理由が記録されるべき'
    );

    System.assertEquals(
      1,
      [SELECT COUNT() FROM FeedItem WHERE Id = :orphanFi.Id],
      '復元できていない場合は新FeedItemを削除しないべき'
    );

    ChatterMigrationLog__c afterEmpty = [
      SELECT RolledBack__c
      FROM ChatterMigrationLog__c
      WHERE Id = :emptyLog.Id
    ];
    System.assertEquals(
      true,
      afterEmpty.RolledBack__c,
      '移行されていないログは戻すものが無いので完了扱いにするべき'
    );

    // 未ロールバックのログが残っている取引先はフラグを触らない
    Account afterSecondary = [
      SELECT ChatterMigrated__c
      FROM Account
      WHERE Id = :secondaryId
    ];
    System.assertEquals(
      false,
      afterSecondary.ChatterMigrated__c,
      '対象ログが全て完了した取引先はフラグが外れるべき'
    );
  }
}
