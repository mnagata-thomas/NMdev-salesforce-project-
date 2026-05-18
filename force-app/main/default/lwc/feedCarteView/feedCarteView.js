import { LightningElement, api, wire } from 'lwc';
import { getRecord, getFieldValue } from 'lightning/uiRecordApi';

const OBJECT_API = 'FeedCarte__c';

function formatCell(value) {
    if (value === null || value === undefined || value === '') {
        return '—';
    }
    return value;
}

const FIELDS = [
    `${OBJECT_API}.PreStarterFeedShape__c`,
    `${OBJECT_API}.PreStarterFeedMonthlyUsage__c`,
    `${OBJECT_API}.PreStarterFeedComposition__c`,
    `${OBJECT_API}.PreStarterFeedPigUsage__c`,
    `${OBJECT_API}.PreStarterFeedBrandMaker__c`,
    `${OBJECT_API}.StarterFeedShape__c`,
    `${OBJECT_API}.StarterFeedMonthlyUsage__c`,
    `${OBJECT_API}.StarterFeedComposition__c`,
    `${OBJECT_API}.StarterFeedPigUsage__c`,
    `${OBJECT_API}.StarterFeedBrandMaker__c`
];

/** 行の並びは画面イメージに合わせる（列＝前期・後期） */
const METRIC_ROWS = [
    {
        id: 'shape',
        label: '形状',
        preField: `${OBJECT_API}.PreStarterFeedShape__c`,
        postField: `${OBJECT_API}.StarterFeedShape__c`
    },
    {
        id: 'brandMaker',
        label: '銘柄／メーカー',
        preField: `${OBJECT_API}.PreStarterFeedBrandMaker__c`,
        postField: `${OBJECT_API}.StarterFeedBrandMaker__c`
    },
    {
        id: 'monthlyUsage',
        label: '月平均使用量(トン/月)',
        preField: `${OBJECT_API}.PreStarterFeedMonthlyUsage__c`,
        postField: `${OBJECT_API}.StarterFeedMonthlyUsage__c`
    },
    {
        id: 'composition',
        label: '構成%',
        preField: `${OBJECT_API}.PreStarterFeedComposition__c`,
        postField: `${OBJECT_API}.StarterFeedComposition__c`
    },
    {
        id: 'pigUsage',
        label: '肉豚1頭当り使用量(kg/頭)',
        preField: `${OBJECT_API}.PreStarterFeedPigUsage__c`,
        postField: `${OBJECT_API}.StarterFeedPigUsage__c`
    }
];

export default class FeedCarteView extends LightningElement {
    @api recordId;

    @wire(getRecord, { recordId: '$recordId', fields: FIELDS })
    wiredRecord({ data, error }) {
        if (data) {
            this._error = undefined;
            this.metricRows = METRIC_ROWS.map((m) => ({
                id: m.id,
                label: m.label,
                pre: formatCell(getFieldValue(data, m.preField)),
                post: formatCell(getFieldValue(data, m.postField))
            }));
        } else if (error) {
            this._error = error;
            this.metricRows = [];
        }
    }

    metricRows = [];
    _error;

    get hasRecordId() {
        return Boolean(this.recordId);
    }

    get errorMessage() {
        return this._error?.body?.message || this._error?.message;
    }
}