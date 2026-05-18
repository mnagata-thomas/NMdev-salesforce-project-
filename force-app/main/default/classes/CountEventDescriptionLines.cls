public with sharing class CountEventDescriptionLines {

    public class InputWrapper {
        @InvocableVariable(required=true)
        public Id recordId; // Event レコードの ID
    }

    public class OutputWrapper {
        @InvocableVariable
        public Integer lineCount; // 改行数 + 1 の行数
    }

    @InvocableMethod(label='Count Event Description Lines' description='EventレコードのDescriptionの行数をカウントします')
    public static List<OutputWrapper> countLines(List<InputWrapper> inputList) {
        List<OutputWrapper> results = new List<OutputWrapper>();

        // レコードIDをまとめて取得（パフォーマンス向上）
        Set<Id> eventIds = new Set<Id>();
        for (InputWrapper input : inputList) {
            if (input.recordId != null) {
                eventIds.add(input.recordId);
            }
        }

        Map<Id, Event> eventMap = new Map<Id, Event>(
            [SELECT Id, Description FROM Event WHERE Id IN :eventIds]
        );

        for (InputWrapper input : inputList) {
            OutputWrapper output = new OutputWrapper();
            Event ev = eventMap.get(input.recordId);

            if (ev != null && !String.isBlank(ev.Description)) {
                output.lineCount = ev.Description.split('\n').size();
            } else {
                output.lineCount = 0;
            }

            results.add(output);
        }

        return results;
    }
}