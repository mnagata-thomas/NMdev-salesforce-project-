/**
 * ChatterMigrationNotifierTest
 *
 * R1（エラー通知）のテスト。
 *
 * 【前提】
 * ApexEmailNotification はテストクラスから作成・削除できないため、
 * 「宛先あり」「宛先0件」の両方を検証するには recipientsOverride を差し替える。
 * 実際の組織設定を読む経路は testGetRecipientsDoesNotThrow で
 * 「例外を投げずに List を返すこと」までを確認する。
 *
 * 【注意】
 * enqueue のテストは Test.startTest() / stopTest() で囲まない。
 * 囲むと stopTest で ChatterMigrationErrorRaiser が実行されて例外を投げ、
 * テストそのものが失敗する。囲まなければ非同期ジョブは実行されない。
 */
@isTest
private class ChatterMigrationNotifierTest {
  private static Account makeAccount(String name) {
    Account a = new Account(Name = name);
    insert a;
    // CrmCode__c は自動採番のため insert 後に再クエリする
    return [SELECT Id, Name, CrmCode__c FROM Account WHERE Id = :a.Id];
  }

  /**
   * A-3: 失敗0件のときは通知しない（メールも enqueue もしない）。
   */
  @isTest
  static void testSilentWhenNoFailure() {
    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'nobody@example.com'
    };

    Integer mailBefore = Limits.getEmailInvocations();
    Integer queueBefore = Limits.getQueueableJobs();

    ChatterMigrationNotifier.notifyIfAny(
      'Step3（旧投稿の削除）',
      0,
      null,
      new Set<Id>()
    );
    ChatterMigrationNotifier.notifyIfAny(
      'Step3（旧投稿の削除）',
      null,
      'ignored',
      new Set<Id>()
    );

    System.assertEquals(
      mailBefore,
      Limits.getEmailInvocations(),
      '失敗0件ではメールを送らないこと'
    );
    System.assertEquals(
      queueBefore,
      Limits.getQueueableJobs(),
      '失敗0件では ErrorRaiser を enqueue しないこと'
    );
    System.assertEquals(false, ChatterMigrationNotifier.lastEmailSent);
    System.assertEquals(false, ChatterMigrationNotifier.lastRaiserEnqueued);
  }

  /**
   * A-2 / A-4: 宛先が1件以上あれば独自メールを1通送る。
   */
  @isTest
  static void testSendsEmailWhenRecipientExists() {
    Account acc = makeAccount('ZZTestNotifyA');
    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'dev.null@example.com'
    };

    Integer mailBefore = Limits.getEmailInvocations();
    Integer queueBefore = Limits.getQueueableJobs();

    ChatterMigrationNotifier.notifyIfAny(
      'Step1（投稿のコピー）',
      3,
      'STRING_TOO_LONG',
      new Set<Id>{ acc.Id }
    );

    System.assertEquals(
      mailBefore + 1,
      Limits.getEmailInvocations(),
      '宛先があるときはメールを1通送ること'
    );
    System.assertEquals(
      queueBefore,
      Limits.getQueueableJobs(),
      '宛先があるときは ErrorRaiser を enqueue しないこと'
    );
    System.assertEquals(true, ChatterMigrationNotifier.lastEmailSent);
    System.assertEquals(false, ChatterMigrationNotifier.lastRaiserEnqueued);
  }

  /**
   * A-5: 宛先が0件のときは ErrorRaiser 経路に振られること。
   *
   * 【実機確認に振り替えた部分】
   * 「実際に enqueue して例外が投げられること」はテストで検証できない。
   * startTest/stopTest で囲まなくても enqueue した Queueable はテストの最後に
   * 実行され、投げた例外がそのままテストの失敗になる（2026-08-26 実機確認）。
   * したがってここでは「ErrorRaiser 経路に振られたこと」までを検証し、
   * 実際の例外メール受信は NMfeed.dev の手動シナリオで確認する
   * （リリース手順書 4.4 の確認2-b）。
   *
   * 例外そのものの内容は ChatterMigrationErrorRaiserTest が
   * execute() を直接呼んで検証している。
   */
  @isTest
  static void testRoutesToRaiserWhenNoRecipient() {
    ChatterMigrationNotifier.recipientsOverride = new List<String>();

    Integer mailBefore = Limits.getEmailInvocations();

    ChatterMigrationNotifier.notifyIfAny(
      'Step2（コメント・添付の移行）',
      2,
      'ENTITY_IS_DELETED',
      new Set<Id>()
    );

    System.assertEquals(
      true,
      ChatterMigrationNotifier.lastRaiserEnqueued,
      '宛先0件のときは ErrorRaiser 経路に振られること'
    );
    System.assertEquals(
      mailBefore,
      Limits.getEmailInvocations(),
      '宛先0件のときは独自メールを送らないこと'
    );
    System.assertEquals(false, ChatterMigrationNotifier.lastEmailSent);
  }

  /**
   * テスト中は既定で enqueue しない（他のテストを巻き込まないためのガード）。
   * lastRaiserEnqueued は true になるが Queueable は積まれない。
   */
  @isTest
  static void testEnqueueSkippedInTestByDefault() {
    ChatterMigrationNotifier.recipientsOverride = new List<String>();
    ChatterMigrationNotifier.allowEnqueueInTest = false;

    Integer queueBefore = Limits.getQueueableJobs();
    ChatterMigrationNotifier.notifyIfAny(
      'Step3（旧投稿の削除）',
      1,
      'ERR',
      new Set<Id>()
    );

    System.assertEquals(
      queueBefore,
      Limits.getQueueableJobs(),
      '既定ではテスト中に Queueable を積まないこと'
    );
    System.assertEquals(
      true,
      ChatterMigrationNotifier.lastRaiserEnqueued,
      '通知経路としては ErrorRaiser 側に振られたと記録されること'
    );
  }

  /**
   * 本文にフェーズ名・失敗件数・代表エラー・取引先・ログURLが載ること。
   */
  @isTest
  static void testBodyContainsKeyFacts() {
    Account acc = makeAccount('ZZTestNotifyB');
    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'dev.null@example.com'
    };

    ChatterMigrationNotifier.notifyIfAny(
      'Step1.5（行動の付け替え）',
      7,
      'FIELD_CUSTOM_VALIDATION_EXCEPTION',
      new Set<Id>{ acc.Id }
    );

    String body = ChatterMigrationNotifier.lastBody;
    System.assertNotEquals(null, body, '本文が組み立てられること');
    System.assert(
      body.contains('Step1.5（行動の付け替え）'),
      'フェーズ名が載ること: ' + body
    );
    System.assert(body.contains('7 件'), '失敗件数が載ること: ' + body);
    System.assert(
      body.contains('FIELD_CUSTOM_VALIDATION_EXCEPTION'),
      '代表エラーが載ること: ' + body
    );
    System.assert(
      body.contains(acc.CrmCode__c),
      '対象取引先のCRMコードが載ること: ' + body
    );
    System.assert(
      body.contains('ChatterMigrationLog__c'),
      'ログURLが載ること: ' + body
    );
  }

  /**
   * 代表エラーが空・対象取引先が空でも本文が組み立てられること。
   */
  @isTest
  static void testBodyHandlesBlanks() {
    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'dev.null@example.com'
    };

    ChatterMigrationNotifier.notifyIfAny(null, 1, null, null);

    String body = ChatterMigrationNotifier.lastBody;
    System.assertNotEquals(null, body);
    System.assert(
      body.contains('(不明)'),
      'フェーズ名が空なら (不明) と出ること: ' + body
    );
    System.assert(
      body.contains('(記録なし)'),
      '代表エラーが空なら (記録なし) と出ること: ' + body
    );
    System.assert(
      body.contains('(なし)'),
      '対象取引先が空なら (なし) と出ること: ' + body
    );
  }

  /**
   * 取引先が上限を超える場合に「ほか N 件」が付くこと。
   */
  @isTest
  static void testBodyTruncatesAccountList() {
    List<Account> accs = new List<Account>();
    for (Integer i = 0; i < 12; i++) {
      accs.add(new Account(Name = 'ZZTestNotifyMany' + i));
    }
    insert accs;
    Set<Id> ids = new Set<Id>();
    for (Account a : accs)
      ids.add(a.Id);

    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'dev.null@example.com'
    };

    ChatterMigrationNotifier.notifyIfAny(
      'Step2（コメント・添付の移行）',
      12,
      'ERR',
      ids
    );

    String body = ChatterMigrationNotifier.lastBody;
    System.assert(
      body.contains('ほか 2 件'),
      '上限10件を超えた分は「ほか 2 件」と表示されること: ' + body
    );
  }

  // ==================================================================
  // 共有ヘルパー: Collector
  //
  // 4本のバッチはDML失敗時にしかこの処理を通らないため、バッチの中に置くと
  // 永久に未被覆になる。ここで直接呼んで検証する。
  // ==================================================================

  /**
   * 失敗の累積・代表エラーの保持・取引先の収集が正しく動くこと。
   */
  @isTest
  static void testCollectorAccumulates() {
    Account acc = makeAccount('ZZTestCollector');
    ChatterMigrationNotifier.Collector c = new ChatterMigrationNotifier.Collector();

    System.assertEquals(false, c.hasFailure(), '初期状態では失敗なし');
    System.assertEquals(0, c.failureCount);
    System.assertEquals(null, c.firstError);

    c.record('1件目のエラー', acc.Id);
    c.record('2件目のエラー', acc.Id);

    System.assertEquals(2, c.failureCount, '件数が累積すること');
    System.assertEquals(
      '1件目のエラー',
      c.firstError,
      '代表エラーは最初の1件だけ'
    );
    System.assertEquals(
      1,
      c.failedAccountIds.size(),
      '同じ取引先は重複しないこと'
    );
    System.assertEquals(true, c.hasFailure());
  }

  /**
   * 旧FeedItemId 単位の理由保持。同じIdに複数の失敗が来たら最初の1件を残すこと。
   */
  @isTest
  static void testCollectorKeepsFirstErrorPerFeedItem() {
    ChatterMigrationNotifier.Collector c = new ChatterMigrationNotifier.Collector();
    String oldFi = '0D5ZZZZZZZZZZZZZZZ';

    c.record('先に起きたエラー', null, oldFi);
    c.record('後から起きたエラー', null, oldFi);

    System.assertEquals(2, c.failureCount, '件数は両方数えること');
    System.assertEquals(true, c.has(oldFi));
    System.assertEquals(
      '先に起きたエラー',
      c.errorFor(oldFi),
      '同じ旧FeedItemには最初の1件を残すこと'
    );
    System.assertEquals(1, c.errorByOldFeedItemId.size());
  }

  /**
   * 取引先Id・旧FeedItemId が null / 空でも壊れないこと。
   */
  @isTest
  static void testCollectorHandlesNulls() {
    ChatterMigrationNotifier.Collector c = new ChatterMigrationNotifier.Collector();

    c.record('取引先不明のエラー', null);
    c.record('旧FeedItem不明のエラー', null, null);
    c.record('旧FeedItemが空文字のエラー', null, '   ');

    System.assertEquals(3, c.failureCount);
    System.assertEquals(
      0,
      c.failedAccountIds.size(),
      'null の取引先は入らないこと'
    );
    System.assertEquals(
      0,
      c.errorByOldFeedItemId.size(),
      'null / 空白の旧FeedItemIdは入らないこと'
    );
    System.assertEquals(false, c.has(null));
    System.assertEquals(null, c.errorFor(null));
  }

  /**
   * Collector を渡す notifyIfAny の2つのオーバーロードが動くこと。
   */
  @isTest
  static void testNotifyIfAnyWithCollector() {
    Account acc = makeAccount('ZZTestCollectorNotify');
    ChatterMigrationNotifier.recipientsOverride = new List<String>{
      'dev.null@example.com'
    };

    Integer mailBefore = Limits.getEmailInvocations();

    // null と 0件は無音
    ChatterMigrationNotifier.notifyIfAny(
      'Step1（投稿のコピー）',
      (ChatterMigrationNotifier.Collector) null
    );
    ChatterMigrationNotifier.notifyIfAny(
      'Step1（投稿のコピー）',
      new ChatterMigrationNotifier.Collector()
    );
    System.assertEquals(
      mailBefore,
      Limits.getEmailInvocations(),
      'Collector が null / 0件なら通知しないこと'
    );

    ChatterMigrationNotifier.Collector c = new ChatterMigrationNotifier.Collector();
    c.record('集計されたエラー', acc.Id);

    ChatterMigrationNotifier.notifyIfAny('Step1（投稿のコピー）', c);
    System.assertEquals(
      mailBefore + 1,
      Limits.getEmailInvocations(),
      'Collector 版で1通送られること'
    );
    System.assert(
      ChatterMigrationNotifier.lastBody.contains('集計されたエラー'),
      '代表エラーが本文に載ること: ' + ChatterMigrationNotifier.lastBody
    );

    // 対象取引先を差し替える版（Step1.5 が使う）
    ChatterMigrationNotifier.notifyIfAny(
      'Step1.5（行動の付け替え）',
      c,
      new Set<Id>{ acc.Id }
    );
    System.assertEquals(
      mailBefore + 2,
      Limits.getEmailInvocations(),
      '取引先差し替え版でも1通送られること'
    );
    System.assert(
      ChatterMigrationNotifier.lastBody.contains('Step1.5（行動の付け替え）'),
      'フェーズ名が差し替わること: ' + ChatterMigrationNotifier.lastBody
    );

    ChatterMigrationNotifier.notifyIfAny(
      'Step1.5（行動の付け替え）',
      (ChatterMigrationNotifier.Collector) null,
      new Set<Id>{ acc.Id }
    );
    System.assertEquals(
      mailBefore + 2,
      Limits.getEmailInvocations(),
      '取引先差し替え版でも null なら通知しないこと'
    );
  }

  // ==================================================================
  // 共有ヘルパー: recordErrorOnLogs
  // ==================================================================

  /**
   * A-1: 旧FeedItemId をキーに、対応する移行ログの MigrationError__c へ書けること。
   * Step1.5 は scope が移行ログではないため、この経路を使う。
   */
  @isTest
  static void testRecordErrorOnLogsWritesField() {
    Account acc = makeAccount('ZZTestRecordErr');
    String oldFi = '0D5ZZZZZZZZZZZZZZZ';

    ChatterMigrationLog__c log = new ChatterMigrationLog__c(
      FeedItemId__c = oldFi,
      NewFeedItemId__c = '0D5YYYYYYYYYYYYYYY',
      SourceAccount__c = acc.Id,
      TargetAccount__c = acc.Id,
      Step1Complete__c = true,
      Step2Complete__c = false,
      Step3Complete__c = false,
      RolledBack__c = false
    );
    insert log;

    ChatterMigrationNotifier.recordErrorOnLogs(
      'Step1.5（行動の付け替え）',
      new Map<String, String>{ oldFi => 'テスト用の失敗理由' }
    );

    ChatterMigrationLog__c after = [
      SELECT MigrationError__c
      FROM ChatterMigrationLog__c
      WHERE Id = :log.Id
    ];
    System.assertNotEquals(null, after.MigrationError__c, '記録されること');
    System.assert(
      after.MigrationError__c.startsWith('Step1.5（行動の付け替え）'),
      'フェーズ名から始まること: ' + after.MigrationError__c
    );
    System.assert(
      after.MigrationError__c.contains('テスト用の失敗理由'),
      '理由が載ること: ' + after.MigrationError__c
    );
  }

  /**
   * null / 空 / 該当ログなし のいずれでも何もせず例外も出ないこと。
   */
  @isTest
  static void testRecordErrorOnLogsHandlesNoTarget() {
    ChatterMigrationNotifier.recordErrorOnLogs(
      'Step2（コメント・添付の移行）',
      null
    );
    ChatterMigrationNotifier.recordErrorOnLogs(
      'Step2（コメント・添付の移行）',
      new Map<String, String>()
    );
    ChatterMigrationNotifier.recordErrorOnLogs(
      'Step2（コメント・添付の移行）',
      new Map<String, String>{ '0D5NOTEXISTXXXXXXX' => '該当ログなし' }
    );

    // 注: MigrationError__c は Text(255) だが、ここでは対象ログを作っていないので
    // 全件を取って空であることを確認する
    for (ChatterMigrationLog__c l : [
      SELECT MigrationError__c
      FROM ChatterMigrationLog__c
    ]) {
      System.assertEquals(
        null,
        l.MigrationError__c,
        '該当ログがなければ何も書かれないこと'
      );
    }
  }

  /**
   * ロールバック済みのログには書かないこと。
   */
  @isTest
  static void testRecordErrorOnLogsSkipsRolledBack() {
    Account acc = makeAccount('ZZTestRecordErrRolled');
    String oldFi = '0D5ROLLEDBACKXXXXX';

    insert new ChatterMigrationLog__c(
      FeedItemId__c = oldFi,
      NewFeedItemId__c = '0D5YYYYYYYYYYYYYYY',
      SourceAccount__c = acc.Id,
      TargetAccount__c = acc.Id,
      Step1Complete__c = true,
      RolledBack__c = true
    );

    ChatterMigrationNotifier.recordErrorOnLogs(
      'Step3（旧投稿の削除）',
      new Map<String, String>{ oldFi => '書かれてはいけない理由' }
    );

    ChatterMigrationLog__c after = [
      SELECT MigrationError__c
      FROM ChatterMigrationLog__c
      WHERE FeedItemId__c = :oldFi
      LIMIT 1
    ];
    System.assertEquals(
      null,
      after.MigrationError__c,
      'ロールバック済みのログには書かないこと'
    );
  }

  /**
   * A-4: 実際の ApexEmailNotification を読む経路が例外を投げないこと。
   * 組織の設定状態によって件数は変わるため、件数はアサートしない。
   */
  @isTest
  static void testGetRecipientsDoesNotThrow() {
    ChatterMigrationNotifier.recipientsOverride = null;
    List<String> recipients = ChatterMigrationNotifier.getRecipients();
    System.assertNotEquals(null, recipients, 'null ではなく List を返すこと');
    for (String r : recipients) {
      System.assert(r.contains('@'), 'メールアドレスの形をしていること: ' + r);
    }
  }
}
