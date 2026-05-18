import { LightningElement, api, wire, track } from 'lwc';
import { getRecord, updateRecord, notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';

const OBJECT_API = 'FeedCarte__c';

/** 行は row config で追加しやすくする（繁殖明細などは別配列に分ける想定） */
const FEEDING_ROW_DEFINITIONS = [
    {
        key: 'preStarter',
        label: '人工乳前期',
        fields: {
            shape: 'PreStarterFeedShape__c',
            brand: 'PreStarterFeedBrandMaker__c',
            monthly: 'PreStarterFeedMonthlyUsage__c',
            composition: 'PreStarterFeedComposition__c',
            pig: 'PreStarterFeedPigUsage__c'
        }
    },
    {
        key: 'starter',
        label: '人工乳後期',
        fields: {
            shape: 'StarterFeedShape__c',
            brand: 'StarterFeedBrandMaker__c',
            monthly: 'StarterFeedMonthlyUsage__c',
            composition: 'StarterFeedComposition__c',
            pig: 'StarterFeedPigUsage__c'
        }
    },
    {
        key: 'piglet',
        label: '子豚期',
        fields: {
            shape: 'PigletFeedShape__c',
            brand: 'PigletFeedBrandMaker__c',
            monthly: 'PigletFeedMonthlyUsage__c',
            composition: 'PigletFeedComposition__c',
            pig: 'PigletFeedPigUsage__c'
        }
    },
    {
        key: 'pork',
        label: '肉豚期',
        fields: {
            shape: 'PorkFeedShape__c',
            brand: 'PorkFeedBrandMaker__c',
            monthly: 'PorkFeedMonthlyUsage__c',
            composition: 'PorkFeedComposition__c',
            pig: 'PorkFeedPigUsage__c'
        }
    }
];

const COLUMN_DEFS = [
    { fieldKey: 'shape', label: '形状', inputType: 'text' },
    { fieldKey: 'brand', label: '銘柄/メーカー', inputType: 'text' },
    {
        fieldKey: 'monthly',
        label: '月平均使用量(ﾄﾝ/月）',
        inputType: 'number',
        step: '0.1'
    },
    {
        fieldKey: 'composition',
        label: '構成%',
        inputType: 'number',
        step: '0.01'
    },
    {
        fieldKey: 'pig',
        label: '肉豚1頭当り使用量(kg/頭）',
        inputType: 'number',
        step: '0.1'
    }
];

function flattenFieldApis(rows) {
    const apis = [];
    rows.forEach((row) => {
        COLUMN_DEFS.forEach((col) => {
            apis.push(row.fields[col.fieldKey]);
        });
    });
    return apis;
}

const ALL_FIELD_APIS = flattenFieldApis(FEEDING_ROW_DEFINITIONS);

const FIELDS_FOR_GET_RECORD = ALL_FIELD_APIS.map((f) => `${OBJECT_API}.${f}`);

export default class FeedingDetailGrid extends LightningElement {
    @api recordId;

    @track draft = {};
    baseline = {};

    wiredRecordResult;
    @track isSaving = false;
    @track loading = true;
    loadError;

    @wire(getRecord, { recordId: '$recordId', fields: FIELDS_FOR_GET_RECORD })
    wiredFeedCarte(result) {
        this.wiredRecordResult = result;
        const { data, error } = result;
        if (!this.recordId) {
            this.loading = false;
            return;
        }
        if (error) {
            this.loading = false;
            this.loadError = this.reduceError(error);
            this.dispatchEvent(
                new ShowToastEvent({
                    title: '読み込みエラー',
                    message: this.loadError,
                    variant: 'error',
                    mode: 'sticky'
                })
            );
            return;
        }
        if (!data) {
            this.loading = true;
            return;
        }
        this.loading = false;
        this.loadError = undefined;
        const next = {};
        ALL_FIELD_APIS.forEach((api) => {
            next[api] = this.readFieldValue(data, api);
        });
        this.draft = next;
        this.baseline = { ...next };
    }

    readFieldValue(data, fieldApi) {
        const field = data.fields[fieldApi];
        if (!field) {
            return null;
        }
        return field.value === undefined ? null : field.value;
    }

    get hasRecordContext() {
        return Boolean(this.recordId);
    }

    /** 横軸: 肥育区分（人工乳前期〜肉豚期） */
    get periodHeaders() {
        return FEEDING_ROW_DEFINITIONS.map((row) => ({
            key: row.key,
            label: row.label
        }));
    }

    /** 縦軸: 項目（形状〜）、横軸: 区分。右端に肥育合計（数値行のみ） */
    get displayRows() {
        return COLUMN_DEFS.map((col) => {
            const isNumber = col.inputType === 'number';
            const totalFormatted = this.getRowTotalFormatted(col.fieldKey);
            return {
                key: col.fieldKey,
                label: col.label,
                showTotalColumn: isNumber,
                totalFormatted,
                totalTdClass: isNumber
                    ? 'slds-text-align_right feeding-total-col total-numeric'
                    : 'feeding-total-col feeding-total-col_empty',
                cells: FEEDING_ROW_DEFINITIONS.map((row) => {
                    const fieldApi = row.fields[col.fieldKey];
                    const raw = this.draft[fieldApi];
                    return {
                        fieldApi,
                        isNumber,
                        step: col.step,
                        ariaLabel: `${row.label} ${col.label}`,
                        tdClass: isNumber ? 'slds-text-align_right numeric-cell' : '',
                        displayValue: isNumber ? this.formatNumberForInput(raw) : raw ?? ''
                    };
                })
            };
        });
    }

    getRowTotalFormatted(fieldKey) {
        if (fieldKey === 'monthly') {
            return this.totalMonthlyFormatted;
        }
        if (fieldKey === 'composition') {
            return this.totalCompositionFormatted;
        }
        if (fieldKey === 'pig') {
            return this.totalPigFormatted;
        }
        return '';
    }

    formatNumberForInput(value) {
        if (value === null || value === undefined || value === '') {
            return '';
        }
        return value;
    }

    handleCellChange(event) {
        const fieldApi = event.target.dataset.fieldApi;
        if (!fieldApi) {
            return;
        }
        const isNumber = event.target.type === 'number';
        let nextVal;
        if (isNumber) {
            const v = event.detail.value;
            if (v === '' || v === null || v === undefined) {
                nextVal = null;
            } else {
                const n = Number(v);
                nextVal = Number.isFinite(n) ? n : null;
            }
        } else {
            nextVal = event.target.value;
        }
        this.draft = { ...this.draft, [fieldApi]: nextVal };
    }

    get totalMonthly() {
        return FEEDING_ROW_DEFINITIONS.reduce(
            (sum, row) => sum + this.toNumber(this.draft[row.fields.monthly]),
            0
        );
    }

    get totalComposition() {
        return FEEDING_ROW_DEFINITIONS.reduce(
            (sum, row) => sum + this.toNumber(this.draft[row.fields.composition]),
            0
        );
    }

    get totalPig() {
        return FEEDING_ROW_DEFINITIONS.reduce(
            (sum, row) => sum + this.toNumber(this.draft[row.fields.pig]),
            0
        );
    }

    get totalMonthlyFormatted() {
        return this.formatTotal(this.totalMonthly, 1);
    }

    get totalCompositionFormatted() {
        return this.formatTotal(this.totalComposition, 2);
    }

    get totalPigFormatted() {
        return this.formatTotal(this.totalPig, 1);
    }

    formatTotal(value, fractionDigits) {
        if (!Number.isFinite(value)) {
            return '';
        }
        return value.toLocaleString(undefined, {
            minimumFractionDigits: fractionDigits,
            maximumFractionDigits: fractionDigits
        });
    }

    toNumber(value) {
        if (value === null || value === undefined || value === '') {
            return 0;
        }
        const n = Number(value);
        return Number.isFinite(n) ? n : 0;
    }

    get isDirty() {
        return ALL_FIELD_APIS.some((api) => !this.valuesEqual(this.draft[api], this.baseline[api]));
    }

    get saveDisabled() {
        return !this.isDirty || this.isSaving || !this.recordId;
    }

    get cancelDisabled() {
        return !this.isDirty || this.isSaving || !this.recordId;
    }

    valuesEqual(a, b) {
        if (a === b) {
            return true;
        }
        const emptyA = a === null || a === undefined || a === '';
        const emptyB = b === null || b === undefined || b === '';
        if (emptyA && emptyB) {
            return true;
        }
        if (typeof a === 'number' && typeof b === 'number') {
            return Math.abs(a - b) < 1e-9;
        }
        return String(a) === String(b);
    }

    handleCancel() {
        this.draft = { ...this.baseline };
    }

    async handleSave() {
        if (!this.recordId || this.isSaving) {
            return;
        }
        this.isSaving = true;
        const fields = { Id: this.recordId };
        ALL_FIELD_APIS.forEach((api) => {
            fields[api] = this.draft[api];
        });
        try {
            await updateRecord({ fields });
            await notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
            this.baseline = { ...this.draft };
            this.dispatchEvent(
                new ShowToastEvent({
                    title: '保存しました',
                    message: '肥育明細を更新しました。',
                    variant: 'success'
                })
            );
        } catch (error) {
            this.dispatchEvent(
                new ShowToastEvent({
                    title: '保存に失敗しました',
                    message: this.reduceError(error),
                    variant: 'error',
                    mode: 'sticky'
                })
            );
        } finally {
            this.isSaving = false;
        }
    }

    reduceError(error) {
        if (Array.isArray(error.body)) {
            return error.body.map((e) => e.message).join(', ');
        }
        if (error.body && error.body.message) {
            return error.body.message;
        }
        if (error.message) {
            return error.message;
        }
        return '不明なエラーが発生しました。';
    }
}