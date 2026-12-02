/**
 * ChatterMigrationErrorRaiser
 *
 * Chatter移行バッチの失敗を「標準の Apex 例外メール」に引き継ぐためだけの Queueable。
 * 受け取った日本語メッセージを execute でそのまま throw する。
 *
 * 【なぜ Queueable なのか】
 * バッチの finish の中で直接例外を投げると、その直前に呼んでいる
 * Database.executeBatch（移行チェーンの次の弾）の起動が巻き戻る恐れがある。
 * Queueable に逃がせば移行チェーンから完全に分離され、
 * 移行ジョブ自体は Completed のまま、この Queueable だけが Failed になる。
 *
 * 【なぜ例外メールに任せるのか】
 * 標準の Apex 例外メールは ApexEmailNotification（設定 > Apex 例外メール）が
 * 0件でも「最後にクラスを更新した開発者」に飛ぶ。
 * したがってフォールバック用のカスタム設定を自作する必要がない
 * （カスタムオブジェクトの上限も消費しない）。
 *
 * 【本文】
 * 例外メッセージに日本語を入れれば、その日本語がそのまま例外メールの本文に載る。
 */
public class ChatterMigrationErrorRaiser implements Queueable {
  /** このクラスが投げる専用の例外 */
  public class ChatterMigrationNotificationException extends Exception {
  }

  private String message;

  public ChatterMigrationErrorRaiser(String message) {
    this.message = message;
  }

  public void execute(QueueableContext context) {
    throw new ChatterMigrationNotificationException(
      String.isBlank(message)
        ? 'Chatter移行バッチで失敗が発生しました（詳細を取得できませんでした）'
        : message
    );
  }
}
