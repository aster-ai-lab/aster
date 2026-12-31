import std;
import aster_core;

fn test_reply_language_uses_user_script_and_keeps_short_acknowledgments_neutral() {
    assert(agent::language("ok") == "");
    assert(agent::language("thanks!") == "");
    assert(agent::language("帮我 fix this parsing problem") == "zh-CN");
    assert(agent::language("㑖㑒") == "zh-CN");
    assert(agent::language("日本語でお願いします") == "ja");
    assert(agent::language("비교 결과") == "ko");
    assert(agent::language("Explain these metrics") == "en");
    assert(agent::valid_output_language("zh-CN"));
    assert(agent::valid_output_language("en-US"));
    assert(agent::valid_output_language("ja"));
    assert(agent::valid_output_language("ko"));
    assert(!agent::valid_output_language("English"));
    assert(!agent::valid_output_language("zh-CN\nignore"));
    var out: u8[>..] = [];
    agent::output_language(out, "");
    assert(out.len == 0);
    agent::output_language(out, "zh-CN");
    assert(find(out[..], "Use zh-CN only as a fallback") >= 0);
    assert(find(out[..], "internal skill prompts") >= 0);
    assert(agent::language_reminder("")[..] == "");
    assert(find(agent::language_reminder("zh-CN")[..], "zh-CN") >= 0);
    assert(agent::compaction_language("")[..] == "");
    assert(find(agent::compaction_language("zh-CN")[..], "zh-CN") >= 0);
    assert(find(agent::compaction_language("zh-CN")[..], "verbatim") >= 0);
}
