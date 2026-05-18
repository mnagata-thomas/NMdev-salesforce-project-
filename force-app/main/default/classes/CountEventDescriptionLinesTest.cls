@isTest
private class CountEventDescriptionLinesTest {

    @isTest
    static void testCountLinesWithDescription() {
        // 準備：Eventレコードを作成（改行あり）
        Event testEvent = new Event(
            Subject = 'テストイベント',
            StartDateTime = DateTime.now(),
            EndDateTime = DateTime.now().addHours(1),
            Description = '1行目\n2行目\n3行目'
        );
        insert testEvent;

        // フローから渡される形式でInputWrapperを作成
        CountEventDescriptionLines.InputWrapper input = new CountEventDescriptionLines.InputWrapper();
        input.recordId = testEvent.Id;

        List<CountEventDescriptionLines.InputWrapper> inputList = new List<CountEventDescriptionLines.InputWrapper>{ input };

        // メソッドを呼び出し
        List<CountEventDescriptionLines.OutputWrapper> results = CountEventDescriptionLines.countLines(inputList);

        // 検証
        System.assertEquals(1, results.size(), '出力は1件のはず');
        System.assertEquals(3, results[0].lineCount, '行数は3行のはず');
    }

    @isTest
    static void testCountLinesWithBlankDescription() {
        // 空の Description の Event
        Event blankEvent = new Event(
            Subject = '空の説明テスト',
            StartDateTime = DateTime.now(),
            EndDateTime = DateTime.now().addHours(1),
            Description = ''
        );
        insert blankEvent;

        CountEventDescriptionLines.InputWrapper input = new CountEventDescriptionLines.InputWrapper();
        input.recordId = blankEvent.Id;

        List<CountEventDescriptionLines.InputWrapper> inputList = new List<CountEventDescriptionLines.InputWrapper>{ input };

        List<CountEventDescriptionLines.OutputWrapper> results = CountEventDescriptionLines.countLines(inputList);

        System.assertEquals(1, results.size(), '出力は1件のはず');
        System.assertEquals(0, results[0].lineCount, '空のDescriptionなら0行のはず');
    }

    @isTest
    static void testNullRecordId() {
        // レコードIDが null の場合
        CountEventDescriptionLines.InputWrapper input = new CountEventDescriptionLines.InputWrapper();
        input.recordId = null;

        List<CountEventDescriptionLines.InputWrapper> inputList = new List<CountEventDescriptionLines.InputWrapper>{ input };

        List<CountEventDescriptionLines.OutputWrapper> results = CountEventDescriptionLines.countLines(inputList);

        System.assertEquals(1, results.size(), '出力は1件のはず');
        System.assertEquals(0, results[0].lineCount, '無効なレコードIDなので0行のはず');
    }
}