import std;
import json;
import aster_form;

fn test_compact_form() {
    var out: u8[>..] = [];
    let source = """{"root":"策略","state":{"form":{"project":"winter","tries":2,"expired":false,"note":"a\nb"}}}""";
    assert(forms::prepare(source, out));
    assert(forms::check(out));
    assert(find(out, "Textarea") > 0);
    assert(find(out, "Checkbox") < find(out, "Textarea"));
    for values, i in ["""{"tries":1,"expired":true,"project":"May"}""", """{"tries":"1"}""", """{"tries":1,"tries":2}""", """{"project":"yes","permission_grant":true}"""] {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let doc, err = json::parse(values, nodes, buf);
        assert(err.len == 0);
        assert(forms::check(out, doc) == (i == 0));
    }
}

fn test_reject_unsafe_document() {
    for source in [
        """{"root":"a","elements":{"a":{"type":"Card","props":{},"children":["a"]}}}""",
        """{"root":"a","elements":{"a":{"type":"Card","props":{"run":"echo no"}}}}""",
        """{"root":"a","elements":{"a":{"type":"Button","props":{"label":"No","action":"execute"}}}}""",
        """{"root":"a","elements":{"a":{"type":"Text","props":{"content":"a"}},"b":{"type":"Text","props":{"content":"b"}}}}""",
        """{"root":"a","state":{"form":{"x":0,"x":1}}}""",
        """{"root":"a","state":{"form":{"constructor":0}}}""",
        """{"root":"a","state":{"form":{"x":[]}}}""",
        """{"root":"a","state":{"form":{"root":true}}}""",
        """{"root":"a","elements":{"a":{"type":"Input","props":{"label":"Test","value":{"$bindState":"/outside/untrusted"}}}}}""",
        """{"root":"a","elements":{"a":{"type":"Select","props":{"label":"Color","options":["red","red"],"value":{"$bindState":"/form/shade"}}}}}"""
    ] {
        var out: u8[>..] = [];
        assert(!forms::prepare(source, out));
    }
}

fn test_required_form_input() {
    let source = """{"root":"v","elements":{"v":{"type":"Input","props":{"label":"Value","type":"number","min":1,"max":10,"value":{"$bindState":"/form/x"},"required":true}}},"state":{"form":{"x":4}}}""";
    assert(forms::check(source));
    for input, i in ["""{"x":1}""", """{"x":10}""", """{}""", """{"x":0}""", """{"x":false}""", """{"x":11}"""] {
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let item, err = json::parse(input, nodes, buf);
        assert(err.len == 0 && forms::check(source, item) == (i < 2));
    }
}
