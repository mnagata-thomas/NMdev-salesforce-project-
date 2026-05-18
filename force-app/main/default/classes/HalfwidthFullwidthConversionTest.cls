@isTest
public class HalfwidthFullwidthConversionTest {
    @isTest
    static void test01(){
        HalfwidthFullwidthConversion.Input input = new HalfwidthFullwidthConversion.Input();
        
        input.inputString = '';
        
        List<HalfwidthFullwidthConversion.Output> output = HalfwidthFullwidthConversion.getHalfwidthFullwidthConversion(new List<HalfwidthFullwidthConversion.Input>{input});
    }
    @isTest
    static void test02(){
        HalfwidthFullwidthConversion.Input input = new HalfwidthFullwidthConversion.Input();
        
        input.inputString = 'ﾄｰﾏｽ';
        
        List<HalfwidthFullwidthConversion.Output> output = HalfwidthFullwidthConversion.getHalfwidthFullwidthConversion(new List<HalfwidthFullwidthConversion.Input>{input});
    }
    @isTest
    static void test03(){
        HalfwidthFullwidthConversion.Input input = new HalfwidthFullwidthConversion.Input();
        
        input.inputString = 'トーマス';
        
        List<HalfwidthFullwidthConversion.Output> output = HalfwidthFullwidthConversion.getHalfwidthFullwidthConversion(new List<HalfwidthFullwidthConversion.Input>{input});
    }
    @isTest
    static void test04(){
        HalfwidthFullwidthConversion.Input input = new HalfwidthFullwidthConversion.Input();
        
        input.inputString = '*';
        
        List<HalfwidthFullwidthConversion.Output> output = HalfwidthFullwidthConversion.getHalfwidthFullwidthConversion(new List<HalfwidthFullwidthConversion.Input>{input});
    }
    @isTest
    static void test05(){
        HalfwidthFullwidthConversion.Input input = new HalfwidthFullwidthConversion.Input();
        
        input.inputString = 'ｶﾞｷﾞｸﾞｹﾞｺﾞ';
        
        List<HalfwidthFullwidthConversion.Output> output = HalfwidthFullwidthConversion.getHalfwidthFullwidthConversion(new List<HalfwidthFullwidthConversion.Input>{input});
    }
}