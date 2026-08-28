/**
 * ChatterMigrationNotifier
 *
 * Chatter移行バッチ（Step1 / Step1.5 / Step2 / Step3）で発生した失敗を
 * 1通の日本語サマリメールで通知する。
 *
 * 【設計方針】
 * - 呼び出しは各バッチの finish のみ。execute から呼ぶとチャンクごとにメールが飛ぶ。
 * - 失敗件数が0のときは何もしない（正常時は無音にして通知疲れを防ぐ）。
 * - 宛先は「設定 > Apex 例外メール」（ApexEmailNotification）から取得する。
 *   コードにメールアドレスを持たない。環境ごとの二重管理も発生しない。
 * - 宛先が0件のときは ChatterMigrationErrorRaiser を enqueue し、その中で例外を投げる。
 *   標準の Apex 例外メールは ApexEmailNotification が0件でも
 *   「最後にクラスを更新した開発者」に飛ぶため、通知が沈黙することはない。
 * - 【最重要】このクラスは finish の中で決して例外を投げない。
 *   投げると直前に起動した次バッチ（チェーン）が巻き戻る恐れがある。
 *   メール送信も enqueue もすべて try/catch で包んでいる。
 *
 * 【共有ヘルパー】
 * 4本のバッチが同じ「失敗を数える／代表エラーを覚える／対象取引先を集める／
 * ログの MigrationError__c に書く」処理を各自で持っていたため、
 * Collector（内部クラス）と recordErrorOnLogs（static）に集約した。
 *
 * これには2つの意味がある。
 * 1. 重複の解消。通知の仕様を変えるときに1箇所を直せば済む。
 * 2. テスト可能にする。バッチの中に置くと本物のDML失敗が起きないと通らないが、
 *    独立したメソッドならテストから直接呼べる。
 *    バッチ側に残るのは「失敗したらヘルパーを呼ぶ」1行だけで、
 *    その1行はDML失敗を強制できないため引き続きテスト不可。
 *
 * without sharing: 移行バッチと同じシステムコンテキストで、
 * 取引先名の取得と通知先の取得のみを行う。共有ルールに依存させない。
 */
public without sharing class ChatterMigrationNotifier {
  /** 本文に並べる取引先名の上限 */
  private static final Integer ACCOUNT_NAME_LIMIT = 10;

  /**
   * テスト用の宛先注入。
   * ApexEmailNotification はテストクラスから作成・削除できないため、
   * 「宛先あり」と「宛先0件」の両方の分岐をテストするにはここを差し替える。
   * null のときは実際に ApexEmailNotification を読む。
   */
  @TestVisible
  private static List<String> recipientsOverride = null;

  /** テスト検証用（最後に組み立てた本文） */
  @TestVisible
  private static String lastBody = null;
  /** テスト検証用（最後の通知で ErrorRaiser を enqueue したか） */
  @TestVisible
  private static Boolean lastRaiserEnqueued = false;
  /** テスト検証用（最後の通知でメールを送ったか） */
  @TestVisible
  private static Boolean lastEmailSent = false;

  /**
   * テスト実行中に実際に enqueue するかどうか。既定は false（＝テスト中は enqueue しない）。
   *
   * 理由: テスト中に enqueue した ChatterMigrationErrorRaiser は
   * startTest/stopTest で囲まなくてもテストの最後に実行され、
   * 投げた例外がそのままテストの失敗になる（2026-08-26 実機確認）。
   * これを許すと「宛先0件かつ失敗あり」になった任意のテストが巻き込まれる。
   *
   * したがって自動テストでは常に false のままにする。
   * 実際の enqueue と例外メールの受信は NMfeed.dev の手動シナリオで確認する。
   * このフラグは開発者が一時的に本番挙動を確かめたいときだけ true にする。
   */
  @TestVisible
  private static Boolean allowEnqueueInTest = false;

  /**
   * 失敗が1件以上あればサマリを通知する。0件なら何もしない。
   *
   * @param phase             フェーズ名（例: Step2（コメント・添付の移行））
   * @param failureCount      失敗件数
   * @param firstError        代表エラー（最初に発生した1件のメッセージ）
   * @param relatedAccountIds 対象の取引先Id（本文に名前を並べる）
   */
  public static void notifyIfAny(
    String phase,
    Integer failureCount,
    String firstError,
    Set<Id> relatedAccountIds
  ) {
    lastRaiserEnqueued = false;
    lastEmailSent = false;

    if (failureCount == null || failureCount <= 0) {
      return; // 正常時は無音
    }

    String body = buildBody(phase, failureCount, firstError, relatedAccountIds);
    lastBody = body;

    List<String> to = getRecipients();
    if (!to.isEmpty()) {
      sendEmail(to, phase, failureCount, body);
    } else {
      // 宛先0件 → Queueable 経由で例外を投げ、標準の Apex 例外メールに引き継ぐ
      enqueueRaiser(phase, failureCount, body);
    }
  }

  /**
   * Collector に溜めた失敗をそのまま通知する（4本のバッチが使う入口）。
   */
  public static void notifyIfAny(String phase, Collector collected) {
    if (collected == null) {
      return;
    }
    notifyIfAny(
      phase,
      collected.failureCount,
      collected.firstError,
      collected.failedAccountIds
    );
  }

  /**
   * Collector に溜めた失敗を通知する。対象取引先だけ呼び出し側で差し替える版。
   * Step1.5 は失敗した行動から取引先を逆引きしないため、扱っている移行元をそのまま渡す。
   */
  public static void notifyIfAny(
    String phase,
    Collector collected,
    Set<Id> accountIds
  ) {
    if (collected == null) {
      return;
    }
    notifyIfAny(
      phase,
      collected.failureCount,
      collected.firstError,
      accountIds
    );
  }

  // ------------------------------------------------------------------
  // 移行ログへのエラー記録（共有ヘルパー）
  // ------------------------------------------------------------------

  /**
   * 旧FeedItemId をキーにした失敗理由を、対応する移行ログの
   * MigrationError__c に書き込む。
   *
   * scope が移行ログでないバッチ（Step1.5）から使う。
   * scope が移行ログのバッチ（Step2 / Step3）は既存のログ更新に
   * 相乗りさせるため、こちらは呼ばない（DMLを増やさない）。
   *
   * ここでの失敗は debug に落とすだけにする。通知は finish で1通にまとめる。
   */
  public static void recordErrorOnLogs(
    String phase,
    Map<String, String> errorByOldFeedItemId
  ) {
    if (errorByOldFeedItemId == null || errorByOldFeedItemId.isEmpty()) {
      return;
    }
    try {
      Set<String> oldIds = errorByOldFeedItemId.keySet();
      List<ChatterMigrationLog__c> logs = [
        SELECT Id, FeedItemId__c, MigrationError__c
        FROM ChatterMigrationLog__c
        WHERE FeedItemId__c IN :oldIds AND RolledBack__c = FALSE
      ];
      if (logs.isEmpty()) {
        return;
      }
      for (ChatterMigrationLog__c log : logs) {
        // Text(255) なので必ず切り詰める
        log.MigrationError__c = (phase +
          ' 失敗: ' +
          errorByOldFeedItemId.get(log.FeedItemId__c))
          .abbreviate(255);
      }
      List<Database.SaveResult> rs = Database.update(logs, false);
      for (Integer i = 0; i < rs.size(); i++) {
        if (!rs[i].isSuccess()) {
          System.debug(
            'MigrationError__c の記録に失敗: ' +
              rs[i].getErrors()[0].getMessage() +
              ' | LogId: ' +
              logs[i].Id
          );
        }
      }
    } catch (Exception e) {
      // 記録に失敗しても移行チェーンを止めない
      System.debug('MigrationError__c の記録で例外: ' + e.getMessage());
    }
  }

  // ------------------------------------------------------------------
  // 本文
  // ------------------------------------------------------------------

  private static String buildBody(
    String phase,
    Integer failureCount,
    String firstError,
    Set<Id> relatedAccountIds
  ) {
    List<String> lines = new List<String>();
    lines.add('Chatter移行バッチで失敗が発生しました。');
    lines.add('');
    lines.add('フェーズ　　 : ' + (String.isBlank(phase) ? '(不明)' : phase));
    lines.add('失敗件数　　 : ' + failureCount + ' 件');
    lines.add(
      '代表エラー　 : ' +
      (String.isBlank(firstError) ? '(記録なし)' : firstError)
    );
    lines.add('対象取引先　 : ' + describeAccounts(relatedAccountIds));
    lines.add(
      '組織　　　　 : ' +
        UserInfo.getOrganizationName() +
        '（' +
        UserInfo.getOrganizationId() +
        '）'
    );
    lines.add('');
    lines.add('移行ログ一覧 : ' + logListUrl());
    lines.add('');
    lines.add(
      '※ 失敗した行は次サイクルで自動的に再試行されます（Scheduler のセルフヒーリング）。'
    );
    lines.add(
      '※ 同じ失敗が続く場合は ChatterMigrationLog__c の「移行エラー」項目を確認してください。'
    );
    return String.join(lines, '\n');
  }

  /**
   * 取引先名を並べる。件数が多い場合は上限まで並べて「ほかN件」を付ける。
   * ここでの SOQL 失敗は通知そのものを止めないよう握りつぶす。
   */
  private static String describeAccounts(Set<Id> accountIds) {
    if (accountIds == null || accountIds.isEmpty()) {
      return '(なし)';
    }
    try {
      List<String> names = new List<String>();
      for (Account a : [
        SELECT Name, CrmCode__c
        FROM Account
        WHERE Id IN :accountIds
        ORDER BY Name NULLS LAST
        LIMIT :ACCOUNT_NAME_LIMIT
      ]) {
        names.add(
          a.Name +
            '（' +
            (String.isBlank(a.CrmCode__c) ? '-' : a.CrmCode__c) +
            '）'
        );
      }
      if (names.isEmpty()) {
        return '(取得できませんでした / ' + accountIds.size() + ' 件)';
      }
      String result = String.join(names, ' / ');
      if (accountIds.size() > names.size()) {
        result += ' ほか ' + (accountIds.size() - names.size()) + ' 件';
      }
      return result;
    } catch (Exception e) {
      System.debug('取引先名の取得に失敗: ' + e.getMessage());
      return '(取得できませんでした / ' + accountIds.size() + ' 件)';
    }
  }

  /** 移行ログのリストビューURL。URLはハードコードしない。 */
  private static String logListUrl() {
    try {
      return URL.getOrgDomainUrl().toExternalForm() +
        '/lightning/o/ChatterMigrationLog__c/list';
    } catch (Exception e) {
      System.debug('URLの組み立てに失敗: ' + e.getMessage());
      return '(URLを組み立てられませんでした)';
    }
  }

  // ------------------------------------------------------------------
  // 宛先
  // ------------------------------------------------------------------

  /**
   * 「設定 > Apex 例外メール」に登録された宛先を返す。
   * Email 欄の直接指定と、ユーザー指定（UserId）の両方に対応する。
   *
   * 注: ApexEmailNotification は「追加の受信者」を登録するものであり、
   * 0件でも標準の Apex 例外メールは「最後にクラスを更新した開発者」に飛ぶ。
   */
  @TestVisible
  private static List<String> getRecipients() {
    if (recipientsOverride != null) {
      return recipientsOverride;
    }

    Set<String> emails = new Set<String>();
    Set<Id> userIds = new Set<Id>();

    try {
      for (ApexEmailNotification n : [
        SELECT Email, UserId
        FROM ApexEmailNotification
      ]) {
        if (String.isNotBlank(n.Email)) {
          // 1レコードに複数アドレスが入っている場合に備えて分割する
          for (String part : n.Email.split('[;,]')) {
            if (String.isNotBlank(part)) {
              emails.add(part.trim());
            }
          }
        }
        if (n.UserId != null) {
          userIds.add(n.UserId);
        }
      }
      if (!userIds.isEmpty()) {
        for (User u : [SELECT Id, Email FROM User WHERE Id IN :userIds]) {
          if (String.isNotBlank(u.Email)) {
            emails.add(u.Email.trim());
          }
        }
      }
    } catch (Exception e) {
      // 宛先が取れなくても通知経路を止めない（0件として扱い例外メールに引き継ぐ）
      System.debug('通知先の取得に失敗: ' + e.getMessage());
    }

    List<String> result = new List<String>();
    for (String e : emails) {
      if (e.contains('@')) {
        result.add(e);
      }
    }
    return result;
  }

  // ------------------------------------------------------------------
  // 送信 / 例外への引き継ぎ
  // ------------------------------------------------------------------

  private static void sendEmail(
    List<String> to,
    String phase,
    Integer failureCount,
    String body
  ) {
    try {
      Messaging.SingleEmailMessage msg = new Messaging.SingleEmailMessage();
      msg.setToAddresses(to);
      msg.setSubject(
        '[Chatter移行] ' + phase + ' で ' + failureCount + ' 件の失敗'
      );
      msg.setPlainTextBody(body);
      Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ msg }, false);
      lastEmailSent = true;
    } catch (Exception e) {
      // 送信失敗でチェーンを止めない。ログ項目には理由が残っている。
      System.debug('通知メールの送信に失敗: ' + e.getMessage());
    }
  }

  /**
   * 宛先0件のとき、Queueable の中で例外を投げて標準の Apex 例外メールに引き継ぐ。
   * finish の中で直接 throw すると次バッチの起動が巻き戻る恐れがあるため、
   * 必ず Queueable に逃がす。
   */
  private static void enqueueRaiser(
    String phase,
    Integer failureCount,
    String body
  ) {
    try {
      String message =
        '[Chatter移行] ' +
        phase +
        ' で ' +
        failureCount +
        ' 件の失敗（Apex例外メールの宛先が未登録のため例外として通知しています）\n\n' +
        body;

      if (Test.isRunningTest() && !allowEnqueueInTest) {
        // 他のテストを巻き込まないため、テスト中は既定で enqueue しない
        lastRaiserEnqueued = true;
        System.debug(
          'テスト実行中のため ErrorRaiser の enqueue はスキップしました'
        );
        return;
      }

      System.enqueueJob(new ChatterMigrationErrorRaiser(message));
      lastRaiserEnqueued = true;
    } catch (Exception e) {
      // enqueue できなくてもチェーンを止めない
      System.debug(
        'ChatterMigrationErrorRaiser の enqueue に失敗: ' + e.getMessage()
      );
    }
  }

  // ------------------------------------------------------------------
  // 失敗の集計（共有ヘルパー）
  // ------------------------------------------------------------------

  /**
   * 4本のバッチが Database.Stateful のメンバとして持ち、チャンクを跨いで失敗を溜める。
   *
   * バッチの中に同じ処理を書くと、本物のDML失敗を起こせないため永久に未被覆になる。
   * ここに置けばテストから直接 record() を呼んで検証できる。
   *
   * Database.Stateful のメンバはシリアライズされるため、
   * 保持するのは Integer / String / Set<Id> / Map<String,String> のみに限る。
   */
  public class Collector {
    /** 失敗件数（チャンクを跨いで累積） */
    public Integer failureCount = 0;
    /** 代表エラー（最初の1件だけを保持する） */
    public String firstError;
    /** 失敗に関係した取引先Id（本文に名前を並べる） */
    public Set<Id> failedAccountIds = new Set<Id>();
    /** 旧FeedItemId → 失敗理由（移行ログの MigrationError__c に書き戻す） */
    public Map<String, String> errorByOldFeedItemId = new Map<String, String>();

    /**
     * 失敗を1件記録する。ログに紐づけられない失敗（Step1 の投稿作成失敗など）用。
     */
    public void record(String message, Id accountId) {
      failureCount++;
      if (String.isBlank(firstError)) {
        firstError = message;
      }
      if (accountId != null) {
        failedAccountIds.add(accountId);
      }
    }

    /**
     * 失敗を1件記録し、旧FeedItem単位の理由も保持する。
     * 同じ旧FeedItemに複数の失敗が出た場合は最初の1件を残す。
     */
    public void record(String message, Id accountId, String oldFeedItemId) {
      record(message, accountId);
      if (
        String.isNotBlank(oldFeedItemId) &&
        !errorByOldFeedItemId.containsKey(oldFeedItemId)
      ) {
        errorByOldFeedItemId.put(oldFeedItemId, message);
      }
    }

    /** 失敗が1件以上あるか */
    public Boolean hasFailure() {
      return failureCount > 0;
    }

    /** 指定した旧FeedItemに失敗が記録されているか */
    public Boolean has(String oldFeedItemId) {
      return oldFeedItemId != null &&
        errorByOldFeedItemId.containsKey(oldFeedItemId);
    }

    /** 指定した旧FeedItemの失敗理由（無ければ null） */
    public String errorFor(String oldFeedItemId) {
      return oldFeedItemId == null
        ? null
        : errorByOldFeedItemId.get(oldFeedItemId);
    }
  }
}
