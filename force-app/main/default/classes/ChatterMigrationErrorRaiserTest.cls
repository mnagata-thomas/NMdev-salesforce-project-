/**
 * ChatterMigrationErrorRaiserTest
 *
 * A-6: ChatterMigrationErrorRaiser が受け取ったメッセージで例外を投げること。
 *
 * 【注意】
 * System.enqueueJob してから Test.stopTest() すると Queueable が実行されて
 * 例外を投げ、テストそのものが失敗する。
 * そのため execute() を直接呼んで例外を捕まえる形で検証する。
 * enqueue されること自体は ChatterMigrationNotifierTest で確認している。
 */
@isTest
private class ChatterMigrationErrorRaiserTest {
  /**
   * 渡した日本語メッセージがそのまま例外メッセージになること。
   * （例外メールの本文にこの日本語が載る）
   */
  @isTest
  static void testThrowsWithGivenMessage() {
    String message = '[Chatter移行] Step2（コメント・添付の移行）で 2 件の失敗';
    Boolean thrown = false;

    try {
      new ChatterMigrationErrorRaiser(message).execute(null);
    } catch (ChatterMigrationErrorRaiser.ChatterMigrationNotificationException e) {
      thrown = true;
      System.assertEquals(
        message,
        e.getMessage(),
        '渡した日本語メッセージがそのまま例外メッセージになること'
      );
    }

    System.assertEquals(true, thrown, '例外が投げられること');
  }

  /**
   * メッセージが空でも例外を投げ、既定の日本語メッセージが入ること。
   */
  @isTest
  static void testThrowsWithBlankMessage() {
    Boolean thrown = false;

    try {
      new ChatterMigrationErrorRaiser('   ').execute(null);
    } catch (ChatterMigrationErrorRaiser.ChatterMigrationNotificationException e) {
      thrown = true;
      System.assert(
        e.getMessage().contains('Chatter移行バッチで失敗が発生しました'),
        '既定のメッセージが入ること: ' + e.getMessage()
      );
    }

    System.assertEquals(true, thrown, 'メッセージが空でも例外が投げられること');
  }

  /**
   * null でも例外を投げること。
   */
  @isTest
  static void testThrowsWithNullMessage() {
    Boolean thrown = false;

    try {
      new ChatterMigrationErrorRaiser(null).execute(null);
    } catch (ChatterMigrationErrorRaiser.ChatterMigrationNotificationException e) {
      thrown = true;
    }

    System.assertEquals(true, thrown, 'null でも例外が投げられること');
  }
}
