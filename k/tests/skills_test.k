import std;
import json;
import aster_skills;
import aster_core;

fn test_skill_metadata_roundtrips_crlf_and_bom() {
    var input = str("\xef\xbb\xbf---\r\nname: \"alpha\"\r\ndescription: >-\r\n  A stable\r\n  workflow.\r\nkind: persona\r\n---\r\nStep one\r\nStep two");
    var doc = skill::Document { .. };
    assert(skill::parse(input, "fallback", doc));
    assert(doc.name[..] == "alpha" && doc.description[..] == "A stable workflow.");
    assert(doc.persona && !doc.scoped && !doc.disabled && doc.content[..] == "Step one\nStep two");
}

fn test_skill_capability_lists_are_intersections() {
    for fields in ["allowed-tools: Read, search(*)", "allowed-tools: [Read, 'search(*)']",
            "allowed-tools:\n  - Read\n  - search(*)", "allowed-tools: \"Read, search(*)\""] {
        var doc = skill::Document { .. };
        let text = str("---\n", fields, "\n---\nProcedure");
        assert(skill::parse(text, "fallback", doc));
        assert(doc.name[..] == "fallback" && doc.scoped);
        assert(permissions::matches(doc.rules, "read", false));
        assert(permissions::matches(doc.rules, "search", false));
        assert(!permissions::matches(doc.rules, "write", false));
    }
    var doc = skill::Document { .. };
    assert(skill::parse("---\nkind: tool\n---\nCheck", "fallback", doc));
    assert(doc.scoped && doc.rules.len == 0);
    var legacy = skill::Document { .. };
    assert(skill::parse("---\nallowed-tools: read ls search\n---\nCheck", "fallback", legacy));
    assert(legacy.rules[..] == "read\nls\nsearch");
}

fn test_skill_invalid_metadata_cannot_enable_invocation() {
    for text in ["---\nname: alpha\nname: beta\n---\nBody", "---\nname: bad\n", "---\nallowed-tools: [read\n---\nBody",
        "---\nkind: other\n---\nBody", "---\ndisable-model-invocation: perhaps\n---\nBody",
        "---\nallowed-tools: Bash(echo\n---\nBody", "---\nname: \"in\\nvalid\"\n---\nBody", "Bare document"] {
        var doc = skill::Document { .. };
        assert(!skill::parse(text, "fallback", doc));
    }
    var hidden = skill::Document { .. };
    assert(skill::parse("---\nname: b\ndisable-model-invocation: true\n---\nInstructions", "alt", hidden) && hidden.disabled);
    assert(!skills::nested("/allowed", "/allowed-other/description"));
    assert(skills::nested("/allowed", "/allowed/review/SKILL.md"));
    assert(policy::access(0, tools::action("Skill"), false, false) == 0);
    assert(policy::access(3, tools::action("Skill"), true, true) == -1);
}

fn test_skill_paths_are_trusted_and_ordered() {
    var cat = config::Catalog { .. };
    let source = """skill_dirs = ["local","/known/good"]""";
    assert(config::parse(source, cat, false) && cat.skill_dirs.len == 0);
    assert(config::parse(source, cat, true));
    assert(config::parse("""skill_dirs += ["more"]""", cat, true));
    assert(cat.skill_dirs[..] == "local\n/known/good\nmore");
    assert(!config::parse("""skill_dirs = ["a\nb"]""", cat, true));
    assert(!config::parse("""skill_dirs = ["x" "y"]""", cat, true));
    assert(config::parse("skill_dirs = []", cat, true) && cat.skill_dirs.len == 0);
}
