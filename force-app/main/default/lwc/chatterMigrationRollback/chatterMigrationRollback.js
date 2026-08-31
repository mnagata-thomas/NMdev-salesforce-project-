/**
 * chatterMigrationRollback
 *
 * Chatter移行ログのレコードページから、そのログが属する（移行元・移行先）ペアの
 * 巻き戻しを要求するクイックアクション。
 *
 * 【この画面の役割】
 *  「何がどれだけ元に戻るのか」を実行前に見せて、確認した上で1回だけ要求させる。
 *  実処理は Apex 側（Waiter → RollbackBatch）が非同期で行うため、この画面は
 *  完了を待たない。進捗は移行ログの項目で確認する。
 *
 * 【@wire を使っていない理由】
 *  getPreCheck は cacheable ではない。「移行チェーンが稼働中か」「既に実行中か」は
 *  数秒で変わるため、クライアントにキャッシュされると古い状態を見て実行させてしまう。
 *  そのため命令的呼び出し（imperative call）にしている。
 *
 * 【二重実行の防止】
 *  ① 実行ボタンは確認チェックが入るまで無効
 *  ② 送信中はボタンを無効にする（isSubmitting）
 *  ③ それでも通った場合に備え、Apex 側の requestRollback が起動直前に再検証する
 *  画面側のガードだけに頼らない。
 */
import { LightningElement, api } from "lwc";
import { CloseActionScreenEvent } from "lightning/actions";
import { ShowToastEvent } from "lightning/platformShowToastEvent";
import { notifyRecordUpdateAvailable } from "lightning/uiRecordApi";
import getPreCheck from "@salesforce/apex/ChatterMigrationRollbackController.getPreCheck";
import requestRollback from "@salesforce/apex/ChatterMigrationRollbackController.requestRollback";

export default class ChatterMigrationRollback extends LightningElement {
  isLoading = true;
  isSubmitting = false;
  acknowledged = false;

  preCheck;
  loadError;
  submitError;
  resultMessage;

  _recordId;
  _loadedFor;

  /**
   * recordId は connectedCallback より**後**に設定されることがある。
   * クイックアクションとして開いた場合に実測（2026/08/31 dev）：
   * connectedCallback の時点では undefined で、Apex が
   * 「ログが指定されていません。」を返し、利用者が「再確認」を押して初めて成立していた。
   *
   * そのため取得のきっかけを connectedCallback ではなく**セッターに置く**。
   * 値が来た瞬間に取得を始めるので、利用者の操作は不要になる。
   */
  @api
  get recordId() {
    return this._recordId;
  }
  set recordId(value) {
    this._recordId = value;
    this.loadIfReady();
  }

  connectedCallback() {
    // recordId が既に設定済みならここで取得が始まる。
    // 未設定なら何もせず、セッターが呼ばれるのを待つ（スピナー表示のまま）。
    this.loadIfReady();
  }

  /**
   * recordId が揃っていれば取得する。
   * セッターは再レンダリングで同じ値のまま複数回呼ばれうるため、
   * **同一レコードで二重に Apex を呼ばない**ようガードする。
   */
  loadIfReady() {
    if (!this._recordId) {
      return;
    }
    if (this._loadedFor === this._recordId) {
      return;
    }
    this._loadedFor = this._recordId;
    this.loadPreCheck();
  }

  async loadPreCheck() {
    this.isLoading = true;
    this.loadError = undefined;
    try {
      this.preCheck = await getPreCheck({ logId: this.recordId });
    } catch (error) {
      this.preCheck = undefined;
      this.loadError = this.toMessage(error);
    } finally {
      this.isLoading = false;
    }
  }

  handleAcknowledgeChange(event) {
    this.acknowledged = event.target.checked;
  }

  async handleExecute() {
    if (this.isSubmitting) {
      return;
    }
    this.isSubmitting = true;
    this.submitError = undefined;
    try {
      this.resultMessage = await requestRollback({
        logId: this.recordId
      });
      // 受付時点で移行ログ自体は変わらないが、この後 Waiter → Batch が
      // 同じレコードを更新する。画面を閉じた先が古いキャッシュを表示しないよう
      // LDS のキャッシュを無効化しておく。
      notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
      this.dispatchEvent(
        new ShowToastEvent({
          title: "ロールバックを受け付けました",
          message: this.resultMessage,
          variant: "success",
          mode: "sticky"
        })
      );
    } catch (error) {
      // 受付できなかった理由はそのまま画面に残す。
      // トーストだけにすると読む前に消えてしまう。
      this.submitError = this.toMessage(error);
    } finally {
      this.isSubmitting = false;
    }
  }

  handleRetry() {
    if (!this._recordId) {
      // recordId がまだ来ていない。セッターが呼ばれるのを待つ。
      this.loadError = undefined;
      this.isLoading = true;
      return;
    }
    // 手動の再試行は二重呼び出しガードを通さない
    this._loadedFor = this._recordId;
    this.loadPreCheck();
  }

  handleClose() {
    // クイックアクションとして開かれている場合はモーダルを閉じる。
    // レコードページに直接置いた場合は何も起きない（想定内）。
    this.dispatchEvent(new CloseActionScreenEvent());
  }

  /**
   * Apex から返る例外を利用者に見せる1文にする。
   * AuraHandledException のメッセージは日本語で用意されているのでそのまま使う。
   * 想定外の形の場合だけ汎用文にフォールバックする。
   */
  toMessage(error) {
    if (!error) {
      return "不明なエラーが発生しました。";
    }
    if (error.body && error.body.message) {
      return error.body.message;
    }
    if (
      Array.isArray(error.body) &&
      error.body.length &&
      error.body[0].message
    ) {
      return error.body[0].message;
    }
    if (error.message) {
      return error.message;
    }
    return "不明なエラーが発生しました。";
  }

  // ------------------------------------------------------------------
  // 表示制御
  // ------------------------------------------------------------------

  get isDone() {
    return !!this.resultMessage;
  }

  get showBlocked() {
    return (
      !this.isLoading &&
      !this.loadError &&
      !this.isDone &&
      this.preCheck &&
      !this.preCheck.canRun
    );
  }

  get showConfirm() {
    return (
      !this.isLoading &&
      !this.loadError &&
      !this.isDone &&
      this.preCheck &&
      this.preCheck.canRun
    );
  }

  get executeDisabled() {
    return !this.acknowledged || this.isSubmitting;
  }

  /**
   * for:each の key に文言そのものを使わないため、行番号を付けて返す。
   * 同じ文言が2回出た場合に描画が壊れるのを防ぐ。
   */
  get warningRows() {
    return this.toRows(this.preCheck ? this.preCheck.warnings : null, "w");
  }

  get noticeRows() {
    return this.toRows(this.preCheck ? this.preCheck.notices : null, "n");
  }

  toRows(items, prefix) {
    if (!items || !items.length) {
      return [];
    }
    return items.map((text, index) => ({
      key: `${prefix}${index}`,
      text
    }));
  }

  get hasWarnings() {
    return this.warningRows.length > 0;
  }

  get hasNotices() {
    return this.noticeRows.length > 0;
  }

  get sourceLabel() {
    return this.accountLabel(
      this.preCheck ? this.preCheck.sourceAccountName : null,
      this.preCheck ? this.preCheck.sourceCrmCode : null
    );
  }

  get targetLabel() {
    return this.accountLabel(
      this.preCheck ? this.preCheck.targetAccountName : null,
      this.preCheck ? this.preCheck.targetCrmCode : null
    );
  }

  accountLabel(name, crmCode) {
    if (!name && !crmCode) {
      return "（不明）";
    }
    if (!crmCode) {
      return name;
    }
    return `${name}（${crmCode}）`;
  }

  /** 復元される件数の一覧。0件も明示的に見せる（「何も戻らない」ことに気づけるように） */
  get countRows() {
    if (!this.preCheck) {
      return [];
    }
    return [
      {
        key: "log",
        label: "巻き戻す移行ログ",
        value: this.preCheck.targetLogCount,
        unit: "件"
      },
      {
        key: "feedItem",
        label: "削除される移行先の投稿",
        value: this.preCheck.feedItemCount,
        unit: "件"
      },
      {
        key: "comment",
        label: "削除されるコメント",
        value: this.preCheck.commentCount,
        unit: "件"
      },
      {
        key: "attachment",
        label: "復元される添付",
        value: this.preCheck.attachmentCount,
        unit: "件"
      },
      {
        key: "event",
        label: "参照が移行元に戻る活動（Event）",
        value: this.preCheck.eventCount,
        unit: "件"
      }
    ];
  }

  get approximateNote() {
    return this.preCheck && this.preCheck.countsAreApproximate
      ? "件数が多いため、コメント・添付の件数は概算です。"
      : null;
  }
}
