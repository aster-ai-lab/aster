import std;
import text.unicode;
import aster_core;
import aster_web;

fn test_baidu_snippet_stops_at_complete_character() {
    var html = str("""<h3><a href="https://example.org/first">中文结果</a>""");
    let start = html.len;
    html.append("""<div class="c-abstract">""");
    while html.len - start < 4095 { html.push('x'); }
    html.append("中文</div>");
    var hits = web::Hits { limit: 1, plain: false, .. };
    assert(web::html_results("baidu", html, hits) && hits.count == 1);
    assert(unicode::valid_utf8(hits.body));
    assert(find(hits.body[..], "中文结果") >= 0 && find(hits.body[..], "xxxxx") >= 0);
}
