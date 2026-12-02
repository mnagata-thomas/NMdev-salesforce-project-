/**
 * ChatterMigrationRetryLimitTest
 *
 * 【R2】移行の自動再試行の上限を、機能としてまとめて検証する。
 *
 * この機能は3つの部品にまたがっている。
 *   ① ChatterMigrationStep3Batch.finish   … 失敗した取引先の試行回数を +1 する
 *   ② ChatterMigrationScheduler           … 上限に達した取引先を候補から外す（A-31）
 *   ③ Flow Account_U_ResetChatterMigratedFlag … 復帰手段として試行回数を0に戻す（A-39）
 *
 * ①は ChatterMigrationCounterRecalcTest / ChatterMigrationStep3BatchTest で検証済み。
 * 本クラスは**未検証だった ② と ③** を担当する。
 *
 * 【背景】2026-08-27 に NMfeed.dev で「移行完了フラグの更新が恒久的に失敗すると
 * 1分ごとにチェーンが回り、そのたびに通知メールが飛ぶ」ことを実測した（15分で66ジョブ）。
 * その歯止めが本当に効くかを確かめるのが目的である。
 *
 * 【設計方針】「効くこと」と「効きすぎないこと」を必ず対で書く。
 * 除外側だけを書くと、常にスキップしてしまう不具合でもテストが通ってしまう。
 */
@isTest
private class ChatterMigrationRetryLimitTest {
  /**
   * マージ先として確定済みのプライマリを作って返す。
   * CrmCode__c は自動採番なので insert 後に再クエリが必要（2回のDMLになる）。
   */
  private static Account newConfirmedPrimary(String name) {
    Account primary = new Account(Name = name);
    insert primary;
    primary = [SELECT Id, CrmCode__c FROM Account WHERE Id = :primary.Id];
    primary.MergeCRM__c = primary.CrmCode__c;
    update primary;
    return primary;
  }

  private static Account reload(Id accountId) {
    return [
      SELECT
        Id,
        MergeCRM__c,
        ChatterMigrated__c,
        ChatterMigrationAttemptCount__c,
        ChatterMigrationTarget__c
      FROM Account
      WHERE Id = :accountId
    ];
  }

  private static Integer step1JobCount() {
    return [
      SELECT COUNT()
      FROM AsyncApexJob
      WHERE
        ApexClass.Name = 'ChatterMigrationStep1Batch'
        AND JobType = 'BatchApex'
    ];
  }

  // ------------------------------------------------------------------
  // A-31: 上限に達した取引先が Scheduler の候補から外れる
  // ------------------------------------------------------------------

  /**
   * A-31: 試行回数が上限（RETRY_LIMIT）に達した取引先は Step1 の対象にならない。
   * これが効かないと、恒久的に失敗する取引先を毎分拾い続けて通知が飛び続ける。
   */
  @isTest
  static void testRetryLimitReachedIsSkipped() {
    Account primary = newConfirmedPrimary('Primary A');

    Account secondary = new Account(
      Name = 'RetryExhausted B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false,
      ChatterMigrationAttemptCount__c = ChatterMigrationCounterRecalc.RETRY_LIMIT
    );
    insert secondary;

    insert new FeedItem(
      ParentId = secondary.Id,
      Body = 'Test',
      Type = 'TextPost'
    );

    // 前提の確認: 試行回数以外の条件はすべて満たしている
    Account before = reload(secondary.Id);
    System.assertEquals(
      true,
      before.ChatterMigrationTarget__c,
      '前提: 移行対象の数式は成立している'
    );
    System.assertEquals(
      false,
      before.ChatterMigrated__c,
      '前提: まだ未移行である'
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assertEquals(
      0,
      step1JobCount(),
      '試行回数が上限に達した取引先は Step1 の対象にならないべき'
    );
  }

  /**
   * A-31（対）: 上限未満なら従来どおり拾われる。
   * このテストが無いと「常にスキップする」不具合でも上のテストが通ってしまう。
   */
  @isTest
  static void testRetryBelowLimitIsStillPicked() {
    Account primary = newConfirmedPrimary('Primary A');

    Account secondary = new Account(
      Name = 'RetryRemaining B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false,
      ChatterMigrationAttemptCount__c = ChatterMigrationCounterRecalc.RETRY_LIMIT -
        1
    );
    insert secondary;

    insert new FeedItem(
      ParentId = secondary.Id,
      Body = 'Test',
      Type = 'TextPost'
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assert(
      step1JobCount() > 0,
      '上限未満なら Step1 は従来どおり起動されるべき'
    );
  }

  /**
   * A-31（対）: 試行回数が未設定（null）でも拾われる。
   *
   * 【重要】SOQL の比較は null を除外する。候補抽出が
   * `ChatterMigrationAttemptCount__c < :retryLimit` だけだと**1度も失敗していない
   * 取引先が全部候補から消える**（既存227件は全部 null）。
   * Scheduler 側で `(... = null OR ... < :retryLimit)` と書いてあることを固定する。
   */
  @isTest
  static void testNullAttemptCountIsStillPicked() {
    Account primary = newConfirmedPrimary('Primary A');

    Account secondary = new Account(
      Name = 'NeverFailed B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = false
      // ChatterMigrationAttemptCount__c は設定しない = null
    );
    insert secondary;

    insert new FeedItem(
      ParentId = secondary.Id,
      Body = 'Test',
      Type = 'TextPost'
    );

    System.assertEquals(
      null,
      reload(secondary.Id).ChatterMigrationAttemptCount__c,
      '前提: 試行回数は null である'
    );

    Test.startTest();
    new ChatterMigrationScheduler().execute(null);
    Test.stopTest();

    System.assert(
      step1JobCount() > 0,
      '試行回数が null の取引先は候補に含まれるべき（SOQL の null 除外に注意）'
    );
  }

  // ------------------------------------------------------------------
  // A-39: MergeCRM__c 変更で移行完了フラグと試行回数が戻る
  // ------------------------------------------------------------------

  /**
   * A-39: Flow Account_U_ResetChatterMigratedFlag（RecordBeforeSave）が
   * MergeCRM__c の変更で移行完了フラグと試行回数を戻す。
   *
   * これは**上限に達して止まった取引先の唯一の復帰手段**であり、
   * 「一度移行した取引先を二度と移行できない」という本番の滞留10件の解決策でもある。
   */
  @isTest
  static void testMergeCrmChangeResetsFlagAndAttemptCount() {
    Account primary1 = newConfirmedPrimary('Primary One');
    Account primary2 = newConfirmedPrimary('Primary Two');

    Account secondary = new Account(
      Name = 'ResetTarget B',
      MergeCRM__c = primary1.CrmCode__c,
      ChatterMigrated__c = true,
      ChatterMigrationAttemptCount__c = ChatterMigrationCounterRecalc.RETRY_LIMIT
    );
    insert secondary;

    // 作成時はフローが発火しない（Update トリガのため）ことも同時に固定する
    Account before = reload(secondary.Id);
    System.assertEquals(
      true,
      before.ChatterMigrated__c,
      '作成時はフローが発火せず、渡した値がそのまま残る'
    );
    System.assertEquals(
      ChatterMigrationCounterRecalc.RETRY_LIMIT,
      before.ChatterMigrationAttemptCount__c,
      '作成時はフローが発火せず、渡した値がそのまま残る'
    );

    Test.startTest();
    update new Account(Id = secondary.Id, MergeCRM__c = primary2.CrmCode__c);
    Test.stopTest();

    Account after = reload(secondary.Id);
    System.assertEquals(
      false,
      after.ChatterMigrated__c,
      'MergeCRM__c の変更で移行完了フラグが解除されるべき'
    );
    System.assertEquals(
      0,
      after.ChatterMigrationAttemptCount__c,
      'MergeCRM__c の変更で試行回数が0に戻るべき（上限からの復帰手段）'
    );
    System.assertEquals(
      primary2.CrmCode__c,
      after.MergeCRM__c,
      'MergeCRM__c 自体は指示どおり変更されているべき'
    );
  }

  /**
   * A-39（対）: MergeCRM__c 以外の更新では発火しない。
   *
   * これが効きすぎると **ChatterMigrationStep3Batch.finish が
   * ChatterMigrated__c = true にした直後にフローが false へ戻してしまい、
   * 移行が永久に完了しなくなる**。デグレードの確認として必須。
   */
  @isTest
  static void testOtherFieldUpdateDoesNotReset() {
    Account primary = newConfirmedPrimary('Primary A');

    Account secondary = new Account(
      Name = 'KeepFlag B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true,
      ChatterMigrationAttemptCount__c = 2
    );
    insert secondary;

    Test.startTest();
    // MergeCRM__c を変えない更新
    update new Account(Id = secondary.Id, Site = 'KeepFlagCheck');
    Test.stopTest();

    Account after = reload(secondary.Id);
    System.assertEquals(
      true,
      after.ChatterMigrated__c,
      'MergeCRM__c を変えない更新では移行完了フラグを戻さないべき'
    );
    System.assertEquals(
      2,
      after.ChatterMigrationAttemptCount__c,
      'MergeCRM__c を変えない更新では試行回数を戻さないべき'
    );
  }

  /**
   * A-39（派生）: MergeCRM__c を空にした場合も戻る。
   * R3 のロールバックは finish で MergeCRM__c を null にするため、
   * その副作用として移行完了フラグも解除されることになる（意図どおり）。
   */
  @isTest
  static void testClearingMergeCrmAlsoResets() {
    Account primary = newConfirmedPrimary('Primary A');

    Account secondary = new Account(
      Name = 'ClearCrm B',
      MergeCRM__c = primary.CrmCode__c,
      ChatterMigrated__c = true,
      ChatterMigrationAttemptCount__c = 1
    );
    insert secondary;

    Test.startTest();
    update new Account(Id = secondary.Id, MergeCRM__c = null);
    Test.stopTest();

    Account after = reload(secondary.Id);
    System.assertEquals(
      false,
      after.ChatterMigrated__c,
      'MergeCRM__c を空にした場合も移行完了フラグが解除される'
    );
    System.assertEquals(
      0,
      after.ChatterMigrationAttemptCount__c,
      'MergeCRM__c を空にした場合も試行回数が0に戻る'
    );
    System.assertEquals(
      false,
      after.ChatterMigrationTarget__c,
      'MergeCRM__c が空なので移行対象の数式も false になる'
    );
  }
}
