import std;
import aster_schema;

fn line_case(pattern: const u8[:], hit: const u8[:], miss: const u8[:]) {
    var issue: u8[>..] = [];
    var compiled = patterns::compile_line(pattern, issue);
    assert(issue.len == 0);
    assert(patterns::line_matches(compiled, hit));
    assert(!patterns::line_matches(compiled, miss));
    assert(patterns::line_matches(compiled, hit));
}

fn test_grep_line_assertions_and_unicode() {
    line_case("^code=", "code=CedarAlpha", "prefix code=CedarAlpha");
    line_case("(?i)^code=", "Code=x", " code=x");
    line_case("code=$", "no code=", "code=x");
    line_case("^code=.$", "code=木", "code=木木");
    line_case("^代码=.+$", "代码=Q2", "代码=");
    line_case("^(?:sky|cedar)$", "cedar", "cedar sky");
    line_case("^$", "", "foo");
    line_case("^a|b$", "cb", "cbc");
    line_case("\\Aword\\z", "word", "words");
    line_case("\\^price\\$", "pay ^price$ here", "price");
    line_case("^[^$]+$", "木", "$");
    line_case("^[一-鿿]$", "江", "A");
    line_case("^\\p{L}+$", "蓝sky", "蓝sky3");
    line_case("unanchored", "plain unanchored query", "other");
    for invalid in ["^[abc", "^\\", "[", "^\\p{bad}$"] {
        var issue: u8[>..] = [];
        let _ = patterns::compile_line(invalid, issue);
        assert(issue.len != 0);
    }
}
