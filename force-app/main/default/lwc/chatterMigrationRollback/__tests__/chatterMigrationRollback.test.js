/**
 * chatterMigrationRollback の Jest テスト。
 *
 * 【何を検証するか】
 *  この画面の役割は「実行できる状態かを見せる」「確認しない限り実行させない」の2つ。
 *  そこだけを検証する。件数の正しさは Apex 側（ChatterMigrationRollbackControllerTest）
 *  で検証済みなので、ここでは重複させない。
 *
 * 【特に落としたくない挙動】
 *  ① canRun = false のときに実行ボタンを出さない
 *  ② 確認チェックを入れるまで実行ボタンが押せない
 *  ③ Apex がエラーを返したら画面に文言が残る（トーストだけで消えない）
 */
import { createElement } from "lwc";
import ChatterMigrationRollback from "c/chatterMigrationRollback";
import getPreCheck from "@salesforce/apex/ChatterMigrationRollbackController.getPreCheck";
import requestRollback from "@salesforce/apex/ChatterMigrationRollbackController.requestRollback";

/**
 * lightning/actions は sfdx-lwc-jest の標準スタブに**含まれていない**
 * （node_modules/@salesforce/sfdx-lwc-jest/src/lightning-stubs に actions が無い）。
 * モックしないと「Cannot find module 'lightning/actions'」でスイート全体が起動しない。
 *
 * jest.config.js の moduleNameMapper に共有スタブを足す方法もあるが、
 * リポジトリ共通の設定ファイルを触らずに済むよう、ここで仮想モックにしている。
 * 他のコンポーネントでも lightning/actions を使うようになったら、
 * 共有スタブ＋moduleNameMapper に移すこと。
 *
 * イベント名 lightning__closeactionscreen は実物と同じにしてある。
 */
jest.mock(
  "lightning/actions",
  () => ({
    CloseActionScreenEvent: class extends CustomEvent {
      constructor() {
        super("lightning__closeactionscreen", {
          bubbles: true,
          composed: true,
          cancelable: true
        });
      }
    }
  }),
  { virtual: true }
);
jest.mock(
  "@salesforce/apex/ChatterMigrationRollbackController.getPreCheck",
  () => ({ default: jest.fn() }),
  { virtual: true }
);
jest.mock(
  "@salesforce/apex/ChatterMigrationRollbackController.requestRollback",
  () => ({ default: jest.fn() }),
  { virtual: true }
);

const LOG_ID = "a14000000000001AAA";

function runnablePreCheck(overrides = {}) {
  return {
    sourceAccountId: "001000000000001AAA",
    sourceAccountName: "セカンダリ商店",
    sourceCrmCode: "U-53354",
    targetAccountId: "001000000000002AAA",
    targetAccountName: "プライマリ商店",
    targetCrmCode: "U-53353",
    targetLogCount: 2,
    feedItemCount: 2,
    commentCount: 3,
    attachmentCount: 0,
    countsAreApproximate: false,
    eventCount: 1,
    canRun: true,
    blockReason: null,
    chainRunning: false,
    waiterPending: false,
    alreadyInProgress: false,
    warnings: [],
    notices: [],
    ...overrides
  };
}

function build() {
  const element = createElement("c-chatter-migration-rollback", {
    is: ChatterMigrationRollback
  });
  element.recordId = LOG_ID;
  document.body.appendChild(element);
  return element;
}

/** recordId を渡さずに DOM へ入れる（クイックアクションで実測した順序の再現） */
function buildWithoutRecordId() {
  const element = createElement("c-chatter-migration-rollback", {
    is: ChatterMigrationRollback
  });
  document.body.appendChild(element);
  return element;
}

// 命令的 Apex 呼び出しの Promise を解決させる
function flush() {
  return Promise.resolve().then(() => Promise.resolve());
}

function buttonByLabel(element, label) {
  return Array.from(
    element.shadowRoot.querySelectorAll("lightning-button")
  ).find((b) => b.label === label);
}

describe("c-chatter-migration-rollback", () => {
  afterEach(() => {
    while (document.body.firstChild) {
      document.body.removeChild(document.body.firstChild);
    }
    jest.clearAllMocks();
  });

  it("確認情報を取得してから、確認チェックが入るまで実行ボタンを押せない", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    const element = build();
    await flush();

    expect(getPreCheck).toHaveBeenCalledWith({ logId: LOG_ID });

    const execute = buttonByLabel(element, "ロールバックを実行");
    expect(execute).toBeTruthy();
    expect(execute.disabled).toBe(true);

    const checkbox = element.shadowRoot.querySelector("lightning-input");
    checkbox.checked = true;
    checkbox.dispatchEvent(new CustomEvent("change"));
    await flush();

    expect(buttonByLabel(element, "ロールバックを実行").disabled).toBe(false);
  });

  it("件数を5行すべて表示する（0件も隠さない）", async () => {
    getPreCheck.mockResolvedValue(
      runnablePreCheck({ attachmentCount: 0, eventCount: 0 })
    );
    const element = build();
    await flush();

    const rows = element.shadowRoot.querySelectorAll("tbody tr");
    expect(rows.length).toBe(5);
    expect(element.shadowRoot.textContent).toContain("U-53354");
    expect(element.shadowRoot.textContent).toContain("U-53353");
  });

  it("実行できない状態では理由を出し、実行ボタンを出さない", async () => {
    getPreCheck.mockResolvedValue(
      runnablePreCheck({
        canRun: false,
        blockReason: "別のロールバックが待機中です。",
        waiterPending: true
      })
    );
    const element = build();
    await flush();

    expect(element.shadowRoot.textContent).toContain(
      "別のロールバックが待機中です。"
    );
    expect(buttonByLabel(element, "ロールバックを実行")).toBeUndefined();
  });

  it("警告と案内をそれぞれ表示する", async () => {
    getPreCheck.mockResolvedValue(
      runnablePreCheck({
        warnings: ["この移行元には別の移行先のログが 2 件あります。"],
        notices: ["移行チェーンが稼働中です。"],
        chainRunning: true
      })
    );
    const element = build();
    await flush();

    expect(element.shadowRoot.textContent).toContain("別の移行先のログが 2 件");
    expect(element.shadowRoot.textContent).toContain(
      "移行チェーンが稼働中です。"
    );
  });

  it("確認情報の取得に失敗したら理由を出して再試行できる", async () => {
    getPreCheck.mockRejectedValue({
      body: { message: "確認情報の取得に失敗しました。" }
    });
    const element = build();
    await flush();

    expect(element.shadowRoot.textContent).toContain(
      "確認情報の取得に失敗しました。"
    );
    expect(buttonByLabel(element, "再試行")).toBeTruthy();
    expect(buttonByLabel(element, "ロールバックを実行")).toBeUndefined();
  });

  it("実行するとApexを1回だけ呼び、受付メッセージを表示する", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    requestRollback.mockResolvedValue("ロールバックを受け付けました。");
    const element = build();
    await flush();

    const checkbox = element.shadowRoot.querySelector("lightning-input");
    checkbox.checked = true;
    checkbox.dispatchEvent(new CustomEvent("change"));
    await flush();

    buttonByLabel(element, "ロールバックを実行").click();
    await flush();

    expect(requestRollback).toHaveBeenCalledTimes(1);
    expect(requestRollback).toHaveBeenCalledWith({ logId: LOG_ID });
    expect(element.shadowRoot.textContent).toContain(
      "ロールバックを受け付けました。"
    );
    // 完了後は実行ボタンを出さない（二重実行の余地を残さない）
    expect(buttonByLabel(element, "ロールバックを実行")).toBeUndefined();
  });

  it("実行が失敗したら理由を画面に残す（トーストだけで消さない）", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    requestRollback.mockRejectedValue({
      body: { message: "この取引先は既にロールバック実行中です。" }
    });
    const element = build();
    await flush();

    const checkbox = element.shadowRoot.querySelector("lightning-input");
    checkbox.checked = true;
    checkbox.dispatchEvent(new CustomEvent("change"));
    await flush();

    buttonByLabel(element, "ロールバックを実行").click();
    await flush();

    expect(element.shadowRoot.textContent).toContain(
      "この取引先は既にロールバック実行中です。"
    );
    // 失敗後は再度押せる状態に戻っていること
    expect(buttonByLabel(element, "ロールバックを実行").disabled).toBe(false);
  });

  // ------------------------------------------------------------------
  // 回帰: recordId が connectedCallback より後に来ても自動で取得する
  //  クイックアクションで実測した不具合（2026/08/31 dev）。
  //  当時は connectedCallback で1回だけ呼んでいたため recordId が undefined で
  //  「ログが指定されていません。」が出て、利用者が「再確認」を押す必要があった。
  // ------------------------------------------------------------------

  it("recordId が来るまで Apex を呼ばない", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    buildWithoutRecordId();
    await flush();

    expect(getPreCheck).not.toHaveBeenCalled();
  });

  it("recordId が後から設定されたら、操作なしで取得して確認画面を出す", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    const element = buildWithoutRecordId();
    await flush();

    // クイックアクションが後から recordId を設定する
    element.recordId = LOG_ID;
    await flush();

    expect(getPreCheck).toHaveBeenCalledTimes(1);
    expect(getPreCheck).toHaveBeenCalledWith({ logId: LOG_ID });
    // 「再確認」を押さずに実行ボタンまで到達していること
    expect(buttonByLabel(element, "ロールバックを実行")).toBeTruthy();
  });

  it("同じ recordId が繰り返し設定されても Apex を1回しか呼ばない", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    const element = build();
    await flush();

    element.recordId = LOG_ID;
    element.recordId = LOG_ID;
    await flush();

    expect(getPreCheck).toHaveBeenCalledTimes(1);
  });

  it("キャンセルでクイックアクションを閉じる", async () => {
    getPreCheck.mockResolvedValue(runnablePreCheck());
    const element = build();
    await flush();

    const handler = jest.fn();
    element.addEventListener("lightning__closeactionscreen", handler);
    buttonByLabel(element, "キャンセル").click();

    expect(handler).toHaveBeenCalled();
    expect(requestRollback).not.toHaveBeenCalled();
  });
});
