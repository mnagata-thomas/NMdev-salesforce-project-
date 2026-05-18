// フローから呼び出し半角文字を全角文字に変換するクラス
global without sharing class HalfwidthFullwidthConversion {
    // フローから受け取る情報を格納するクラス
    global class Input {
        @InvocableVariable(required=false label='変換対象文字列')
        global String inputString;
    }
    // フローへ返却する情報を格納するクラス
    global class Output {
        @InvocableVariable
        global String outputString;

        Output() {
			//空のコンストラクタ
        }
    }
    @InvocableMethod(label='半角文字を全角文字に変換する')
    global static List<Output> getHalfwidthFullwidthConversion(List<Input> inputStringList){
        List<Output> outputResult = new List<Output>();
        
        for (Input rowInput : inputStringList) {
            Output output = new Output();
            output.outputString = convertHalfToFull(rowInput.inputString);
			outputResult.add(output);
        }
        
        return outputResult;
    }
    /**
     * 半角→全角変換
     *
     * @param value 変換元文字列
     * @return 全角文字列
     */
    public static String convertHalfToFull(String value) {
        String result;
        // 変換内容がない場合
        if(String.isEmpty(value)) {
            result = '';
        }else{
            // 全角文字のみなら以降スキップ
            if (Pattern.matches('[^ -~｡-ﾟ]+', value)) {
                result = value;
            }else{
                // 濁音、半濁音は2文字で1文字に変換されるため先に実施
                Map<String, String> halftoFullMap1 = new Map<String, String>{
                                                                            'ｶﾞ' => 'ガ', 'ｷﾞ' => 'ギ', 'ｸﾞ' => 'グ', 'ｹﾞ' => 'ゲ', 'ｺﾞ' => 'ゴ',
                                                                            'ｻﾞ' => 'ザ', 'ｼﾞ' => 'ジ', 'ｽﾞ' => 'ズ', 'ｾﾞ' => 'ゼ', 'ｿﾞ' => 'ゾ',
                                                                            'ﾀﾞ' => 'ダ', 'ﾁﾞ' => 'ヂ', 'ﾂﾞ' => 'ヅ', 'ﾃﾞ' => 'デ', 'ﾄﾞ' => 'ド',
                                                                            'ﾊﾞ' => 'バ', 'ﾋﾞ' => 'ビ', 'ﾌﾞ' => 'ブ', 'ﾍﾞ' => 'ベ', 'ﾎﾞ' => 'ボ',
                                                                            'ﾊﾟ' => 'パ', 'ﾋﾟ' => 'ピ', 'ﾌﾟ' => 'プ', 'ﾍﾟ' => 'ペ', 'ﾎﾟ' => 'ポ',
                                                                            'ｳﾞ' => 'ヴ'
                                                                            };

                Map<String, String> halftoFullMap2 = new Map<String, String>{
                                                                            '!' => '！', '"' => '”', '#' => '＃', '$' => '＄', '%' => '％',
                                                                            '&' => '＆', '\'' => '’', '(' => '（', ')' => '）', '*' => '＊',
                                                                            '+' => '＋', ',' => '，', '-' => '−', '.' => '．', '/' => '／',
                                                                            '0' => '０', '1' => '１', '2' => '２', '3' => '３', '4' => '４',
                                                                            '5' => '５', '6' => '６', '7' => '７', '8' => '８', '9' => '９',
                                                                            ':' => '：', ';' => '；', '<' => '＜', '=' => '＝', '>' => '＞',
                                                                            '?' => '？', '@' => '＠', 'A' => 'Ａ', 'B' => 'Ｂ', 'C' => 'Ｃ',
                                                                            'D' => 'Ｄ', 'E' => 'Ｅ', 'F' => 'Ｆ', 'G' => 'Ｇ', 'H' => 'Ｈ',
                                                                            'I' => 'Ｉ', 'J' => 'Ｊ', 'K' => 'Ｋ', 'L' => 'Ｌ', 'M' => 'Ｍ',
                                                                            'N' => 'Ｎ', 'O' => 'Ｏ', 'P' => 'Ｐ', 'Q' => 'Ｑ', 'R' => 'Ｒ',
                                                                            'S' => 'Ｓ', 'T' => 'Ｔ', 'U' => 'Ｕ', 'V' => 'Ｖ', 'W' => 'Ｗ',
                                                                            'X' => 'Ｘ', 'Y' => 'Ｙ', 'Z' => 'Ｚ', '[' => '［', '\\' => '￥',
                                                                            ']' => '］', '^' => '＾', '_' => '＿', '`' => '‘', 'a' => 'ａ',
                                                                            'b' => 'ｂ', 'c' => 'ｃ', 'd' => 'ｄ', 'e' => 'ｅ', 'f' => 'ｆ',
                                                                            'g' => 'ｇ', 'h' => 'ｈ', 'i' => 'ｉ', 'j' => 'ｊ', 'k' => 'ｋ',
                                                                            'l' => 'ｌ', 'm' => 'ｍ', 'n' => 'ｎ', 'o' => 'ｏ', 'p' => 'ｐ',
                                                                            'q' => 'ｑ', 'r' => 'ｒ', 's' => 'ｓ', 't' => 'ｔ', 'u' => 'ｕ',
                                                                            'v' => 'ｖ', 'w' => 'ｗ', 'x' => 'ｘ', 'y' => 'ｙ', 'z' => 'ｚ',
                                                                            '{' => '｛', '|' => '｜', '}' => '｝', '~' => '〜', ' ' => '　',
                                                                            '｡' => '。', '｢' => '「', '｣' => '」', '､' => '、', '･' => '・',
                                                                            'ｦ' => 'ヲ', 'ｧ' => 'ァ', 'ｨ' => 'ィ', 'ｩ' => 'ゥ', 'ｪ' => 'ェ',
                                                                            'ｫ' => 'ォ', 'ｬ' => 'ャ', 'ｭ' => 'ュ', 'ｮ' => 'ョ', 'ｯ' => 'ッ',
                                                                            'ｰ' => 'ー', 'ｱ' => 'ア', 'ｲ' => 'イ', 'ｳ' => 'ウ', 'ｴ' => 'エ',
                                                                            'ｵ' => 'オ', 'ｶ' => 'カ', 'ｷ' => 'キ', 'ｸ' => 'ク', 'ｹ' => 'ケ',
                                                                            'ｺ' => 'コ', 'ｻ' => 'サ', 'ｼ' => 'シ', 'ｽ' => 'ス', 'ｾ' => 'セ',
                                                                            'ｿ' => 'ソ', 'ﾀ' => 'タ', 'ﾁ' => 'チ', 'ﾂ' => 'ツ', 'ﾃ' => 'テ',
                                                                            'ﾄ' => 'ト', 'ﾅ' => 'ナ', 'ﾆ' => 'ニ', 'ﾇ' => 'ヌ', 'ﾈ' => 'ネ',
                                                                            'ﾉ' => 'ノ', 'ﾊ' => 'ハ', 'ﾋ' => 'ヒ', 'ﾌ' => 'フ', 'ﾍ' => 'ヘ',
                                                                            'ﾎ' => 'ホ', 'ﾏ' => 'マ', 'ﾐ' => 'ミ', 'ﾑ' => 'ム', 'ﾒ' => 'メ',
                                                                            'ﾓ' => 'モ', 'ﾔ' => 'ヤ', 'ﾕ' => 'ユ', 'ﾖ' => 'ヨ', 'ﾗ' => 'ラ',
                                                                            'ﾘ' => 'リ', 'ﾙ' => 'ル', 'ﾚ' => 'レ', 'ﾛ' => 'ロ', 'ﾜ' => 'ワ',
                                                                            'ﾝ' => 'ン', 'ﾞ' => '゛', 'ﾟ' => '゜'
                                                                        };
                // エスケープ必要文字
                Set<String> escapeChars = new Set<String>();
                escapeChars.add('\\');
                escapeChars.add('*');
                escapeChars.add('+');
                escapeChars.add('.');
                escapeChars.add('?');
                escapeChars.add('{');
                escapeChars.add('}');
                escapeChars.add('(');
                escapeChars.add(')');
                escapeChars.add('[');
                escapeChars.add(']');
                escapeChars.add('^');
                escapeChars.add('$');
                escapeChars.add('|');
                escapeChars.add('/');

                for (String key : halftoFullMap1.keySet()) {
                    if (value.contains(key)) {
                        value = value.replaceAll(key, halftoFullMap1.get(key));
                    }
                }

                for (String key : halftoFullMap2.keySet()) {
                    if (value.contains(key)) {
                        String tempKey = key;
                        if (escapeChars.contains(tempKey)) {
                            tempKey = '\\' + tempKey;
                        }
                        value = value.replaceAll(tempKey, halftoFullMap2.get(key));
                    }
                }
                result = value;
            }
        }
        return result;
    }
}