import std;
import aster_core;

fn test_followup_keeps_distinct_questions_and_bounds_unicode() {
    assert(followup::prefix("甲😀βz", 3) == "甲😀β");
    assert(followup::prefix("甲😀βz", 0) == "");
    let raw = """{"primary":" 再跑一次？ ","alternatives":["再跑一次？","",1,"看结果？","看结果？","检查吗?","多余？"]}""";
    assert(followup::validated(raw, false)[..] == """{"primary":"再跑一次？","alternatives":["看结果？","检查吗?"]}""");
    assert(followup::validated(raw, true)[..] == "\"再跑一次？\"");
    var long_question = str("?");
    for i in 159 { long_question.append("😃"); }
    assert(followup::valid_question(long_question));
    long_question.push('!');
    assert(!followup::valid_question(long_question));
}

fn test_followup_ghost_rejects_controls_and_bad_json() {
    assert(followup::validated("{}", true)[..] == "null");
    assert(followup::validated("""{"primary":"No."}""", false)[..] == "null");
    assert(followup::validated("""{"primary":"Yes?\nhi"}""", true)[..] == "null");
    assert(followup::validated("""{"primary":"Yes?\u009b31m"}""", true)[..] == "null");
    assert(followup::validated("""{"primary":"Valid?"}x""", false)[..] == "null");
}
