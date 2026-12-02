import { LightningElement, api, track, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import { updateRecord } from 'lightning/uiRecordApi';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import getEvents from '@salesforce/apex/NissinEventListController.getEvents';
import getAccountOptions from '@salesforce/apex/NissinEventListController.getAccountOptions';
import getUserOptions from '@salesforce/apex/NissinEventListController.getUserOptions';
import getBranchOptions from '@salesforce/apex/NissinEventListController.getBranchOptions';

/** 内容(全文)の折り畳みしきい値（この文字数を超えたら「さらに表示」を出す） */
const DESCRIPTION_CLAMP_LENGTH = 120;

export default class NissinEventList extends LightningElement {
    /** レコードページ配置時に自動で入る。取引先文脈として WhatId フィルタに使う。 */
    @api recordId;

    /** App Builder プロパティ: タイトル。 */
    @api cardTitle = '活動一覧';

    /** App Builder プロパティ: レコードページで recordId を WhatId フィルタに使うか。 */
    @api useRecordContext = false;

    /** App Builder プロパティ: 自分が報告者(Owner)のEventのみ表示するか。 */
    @api myReportsOnly = false;

    /** App Builder プロパティ: 取得上限行数。 */
    @api maxRows = 200;

    /** App Builder プロパティ: 初期表示の日付フィルタ既定日数（本日からの過去N日）。0で無効。 */
    @api defaultRangeDays = 30;

    @track selectedOwnerId = '';
    @track selectedAccountId = '';
    @track selectedBranch = '';
    @track startDate;
    @track endDate;

    @track accountOptions = [];
    @track userOptions = [];
    @track branchOptions = [];
    @track expandedIds = new Set();
    @track editingIds = new Set();
    @track drafts = {};

    rawRows = [];
    wiredResult;
    isLoading = false;
    saveInProgress = false;

    connectedCallback() {
        const today = new Date();
        this.endDate = this.toIsoDate(today);
        const days = Number(this.defaultRangeDays);
        if (Number.isFinite(days) && days > 0) {
            const start = new Date();
            start.setDate(start.getDate() - days);
            this.startDate = this.toIsoDate(start);
        }
    }

    get effectiveRecordId() {
        return this.useRecordContext ? this.recordId : null;
    }

    /** 空文字はId型パラメータに無効なため null に正規化する。 */
    get accountFilterId() {
        return this.selectedAccountId ? this.selectedAccountId : null;
    }

    get ownerFilterId() {
        return this.selectedOwnerId ? this.selectedOwnerId : null;
    }

    get branchFilter() {
        return this.selectedBranch ? this.selectedBranch : null;
    }

    @wire(getAccountOptions, { searchTerm: '' })
    wiredAccounts({ data }) {
        if (data) {
            this.accountOptions = data;
        }
    }

    @wire(getUserOptions, { searchTerm: '' })
    wiredUsers({ data }) {
        if (data) {
            this.userOptions = data;
        }
    }

    @wire(getBranchOptions, { searchTerm: '' })
    wiredBranches({ data }) {
        if (data) {
            this.branchOptions = data;
        }
    }

    @wire(getEvents, {
        startDate: '$startDate',
        endDate: '$endDate',
        recordId: '$effectiveRecordId',
        onlyMine: '$myReportsOnly',
        maxRows: '$maxRows',
        accountId: '$accountFilterId',
        ownerId: '$ownerFilterId',
        branch: '$branchFilter'
    })
    wiredEvents(result) {
        this.wiredResult = result;
        const { data, error } = result;
        this.isLoading = false;
        if (data) {
            this.rawRows = data;
        } else if (error) {
            this.rawRows = [];
            this.toast('読み込みエラー', this.reduceError(error), 'error', 'sticky');
        }
    }

    /** 表示用に整形した行（折り畳み・編集状態・ドラフト値を反映） */
    get rows() {
        return this.rawRows.map((r) => {
            const draft = this.drafts[r.id] || {};
            const isEditing = this.editingIds.has(r.id);
            const isExpanded = this.expandedIds.has(r.id);
            const fullDesc = (draft.description !== undefined ? draft.description : r.description) || '';
            const needsClamp = fullDesc.length > DESCRIPTION_CLAMP_LENGTH;
            const shownDesc = !needsClamp || isExpanded
                ? fullDesc
                : fullDesc.slice(0, DESCRIPTION_CLAMP_LENGTH) + '…';
            return {
                id: r.id,
                ownerName: r.ownerName,
                ownerUrl: r.ownerId ? `/lightning/r/User/${r.ownerId}/view` : null,
                accountName: r.accountName,
                accountUrl: r.whatId ? `/${r.whatId}` : null,
                subject: r.subject,
                recordUrl: `/lightning/r/Event/${r.id}/view`,
                whoName: r.whoName,
                activityDate: draft.activityDate !== undefined ? draft.activityDate : r.activityDate,
                displayDate: this.formatDate(draft.activityDate !== undefined ? draft.activityDate : r.activityDate),
                location: draft.location !== undefined ? draft.location : r.location,
                description: fullDesc,
                shownDescription: shownDesc,
                showToggle: needsClamp,
                isExpanded,
                toggleLabel: isExpanded ? '閉じる' : 'さらに表示',
                isEditing,
                rowClass: isEditing ? 'slds-hint-parent is-editing' : 'slds-hint-parent'
            };
        });
    }

    get rowCount() {
        return this.rawRows ? this.rawRows.length : 0;
    }

    get hasRows() {
        return this.rowCount > 0;
    }

    get hideAccountFilter() {
        return this.useRecordContext && this.recordId;
    }

    get isDirty() {
        return Object.keys(this.drafts).length > 0;
    }

    get saveDisabled() {
        return !this.isDirty || this.saveInProgress;
    }

    /* ---------- フィルタ操作 ---------- */
    handleOwnerSelect(event) {
        this.selectedOwnerId = event.detail.value || '';
    }

    handleAccountSelect(event) {
        this.selectedAccountId = event.detail.value || '';
    }

    handleBranchSelect(event) {
        this.selectedBranch = event.detail.value || '';
    }

    handleStartChange(event) {
        this.startDate = event.target.value || null;
    }

    handleEndChange(event) {
        this.endDate = event.target.value || null;
    }

    handleClearFilter() {
        this.selectedOwnerId = '';
        this.selectedAccountId = '';
        this.selectedBranch = '';
        this.startDate = null;
        this.endDate = null;
    }

    async handleRefresh() {
        this.isLoading = true;
        this.discardDrafts();
        await refreshApex(this.wiredResult);
        this.isLoading = false;
    }

    /* ---------- 内容の折り畳み ---------- */
    handleToggleExpand(event) {
        const id = event.currentTarget.dataset.id;
        const next = new Set(this.expandedIds);
        if (next.has(id)) {
            next.delete(id);
        } else {
            next.add(id);
        }
        this.expandedIds = next;
    }

    /* ---------- 行のインライン編集 ---------- */
    handleEditRow(event) {
        const id = event.currentTarget.dataset.id;
        const next = new Set(this.editingIds);
        next.add(id);
        this.editingIds = next;
    }

    handleCancelRow(event) {
        const id = event.currentTarget.dataset.id;
        const editing = new Set(this.editingIds);
        editing.delete(id);
        this.editingIds = editing;
        const drafts = { ...this.drafts };
        delete drafts[id];
        this.drafts = drafts;
    }

    handleFieldChange(event) {
        const id = event.currentTarget.dataset.id;
        const field = event.currentTarget.dataset.field;
        const value = event.target.value;
        const rowDraft = { ...(this.drafts[id] || {}) };
        rowDraft[field] = value;
        this.drafts = { ...this.drafts, [id]: rowDraft };
    }

    discardDrafts() {
        this.drafts = {};
        this.editingIds = new Set();
    }

    handleCancelAll() {
        this.discardDrafts();
    }

    async handleSave() {
        const ids = Object.keys(this.drafts);
        if (ids.length === 0) {
            return;
        }
        this.saveInProgress = true;
        const updates = ids.map((id) => {
            const d = this.drafts[id];
            const fields = { Id: id };
            if (d.activityDate !== undefined) {
                fields.ActivityDate = d.activityDate || null;
            }
            if (d.location !== undefined) {
                fields.Location = d.location;
            }
            if (d.description !== undefined) {
                fields.Description = d.description;
            }
            return updateRecord({ fields });
        });
        try {
            await Promise.all(updates);
            this.toast('保存しました', `${ids.length}件の活動を更新しました。`, 'success');
            this.discardDrafts();
            await refreshApex(this.wiredResult);
        } catch (error) {
            this.toast('保存に失敗しました', this.reduceError(error), 'error', 'sticky');
        } finally {
            this.saveInProgress = false;
        }
    }

    /* ---------- ユーティリティ ---------- */
    formatDate(value) {
        if (!value) {
            return '';
        }
        return String(value).replaceAll('-', '/');
    }

    toIsoDate(d) {
        const y = d.getFullYear();
        const m = String(d.getMonth() + 1).padStart(2, '0');
        const day = String(d.getDate()).padStart(2, '0');
        return `${y}-${m}-${day}`;
    }

    toast(title, message, variant, mode) {
        this.dispatchEvent(
            new ShowToastEvent({ title, message, variant, mode: mode || 'dismissable' })
        );
    }

    reduceError(error) {
        if (Array.isArray(error.body)) {
            return error.body.map((e) => e.message).join(', ');
        }
        if (error.body && error.body.message) {
            return error.body.message;
        }
        if (error.body && error.body.output && error.body.output.errors) {
            return error.body.output.errors.map((e) => e.message).join(', ');
        }
        return error.message || '不明なエラーが発生しました。';
    }
}