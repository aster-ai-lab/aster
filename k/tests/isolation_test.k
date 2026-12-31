import aster_core;
import std;
import os;

fn test_isolation_key_set_is_closed() {
    for key in [
        "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "DEEPSEEK_API_KEY",
        "CODEX_HOME", "HOME", "USERPROFILE", "ASTER_CONFIG", "ASTER_LOG_FILE",
        "ASTER_QUARK_CDP_URL", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"
    ] { assert(config::strict_isolation_env_key(key)); }
    for key in ["PATH", "LANG", "LC_ALL", "TMPDIR", "ASTER_DEFAULT_MODEL", "SAFE_FIXTURE"] {
        assert(!config::strict_isolation_env_key(key));
    }
}

fn test_isolation_catalog_clears_imports_and_advertises_policy() {
    var cat = config::Catalog {
        imports: config::Imports { cursor: true, grok: true, codex: true, quark: true, .. },
        ..
    };
    config::enable_strict_isolation(cat);
    assert(cat.strict_isolation && cat.deny_imports);
    assert(!cat.imports.cursor && !cat.imports.grok && !cat.imports.codex && !cat.imports.quark);
    let state = config::state(cat, -1);
    assert(find(state[..], "\"accountImportPolicy\":\"isolated\"") >= 0);
}

fn test_isolation_environment_strips_credentials_and_overrides_home() {
    var old_isolation: u8[>..] = [];
    var old_home: u8[>..] = [];
    var old_aster_home: u8[>..] = [];
    let had_isolation = env("ASTER_STRICT_ISOLATION", old_isolation);
    let had_home = env("HOME", old_home);
    let had_aster_home = env("ASTER_HOME", old_aster_home);
    defer {
        if had_isolation { setenv("ASTER_STRICT_ISOLATION", old_isolation); } else { unsetenv("ASTER_STRICT_ISOLATION"); }
        if had_home { setenv("HOME", old_home); } else { unsetenv("HOME"); }
        if had_aster_home { setenv("ASTER_HOME", old_aster_home); } else { unsetenv("ASTER_HOME"); }
    }
    assert(setenv("ASTER_STRICT_ISOLATION", "1") && setenv("HOME", "/fixture-host") && setenv("ASTER_HOME", "/fixture-state"));
    let child = process::environment("OPENAI_API_KEY=override\0CODEX_HOME=/host-codex\0LANG=zh-CN\0SAFE_FIXTURE=kept\0");
    assert(find(child[..], "OPENAI_API_KEY=") < 0);
    assert(find(child[..], "CODEX_HOME=") < 0);
    assert(find(child[..], "HOME=/fixture-state\0") >= 0);
    assert(find(child[..], "USERPROFILE=/fixture-state\0") >= 0);
    assert(find(child[..], "LANG=zh-CN\0") >= 0);
    assert(find(child[..], "SAFE_FIXTURE=kept\0") >= 0);
    assert(find(child[..], "\0\0") == child.len - 2);
}

fn test_isolation_revocation_applies_to_subsequent_environment_builds() {
    var old_isolation: u8[>..] = [];
    let had_isolation = env("ASTER_STRICT_ISOLATION", old_isolation);
    defer { if had_isolation { setenv("ASTER_STRICT_ISOLATION", old_isolation); } else { unsetenv("ASTER_STRICT_ISOLATION"); } }
    unsetenv("ASTER_STRICT_ISOLATION");
    let ordinary = process::environment("OPENAI_API_KEY=before-revocation\0");
    assert(find(ordinary[..], "OPENAI_API_KEY=before-revocation\0") >= 0);
    assert(setenv("ASTER_STRICT_ISOLATION", "1"));
    let revoked = process::environment("OPENAI_API_KEY=after-revocation\0");
    assert(find(revoked[..], "OPENAI_API_KEY=") < 0);
}

fn test_isolation_restart_rebuilds_home_from_current_state() {
    var old_isolation: u8[>..] = [];
    var old_aster_home: u8[>..] = [];
    let had_isolation = env("ASTER_STRICT_ISOLATION", old_isolation);
    let had_aster_home = env("ASTER_HOME", old_aster_home);
    defer {
        if had_isolation { setenv("ASTER_STRICT_ISOLATION", old_isolation); } else { unsetenv("ASTER_STRICT_ISOLATION"); }
        if had_aster_home { setenv("ASTER_HOME", old_aster_home); } else { unsetenv("ASTER_HOME"); }
    }
    assert(setenv("ASTER_STRICT_ISOLATION", "1") && setenv("ASTER_HOME", "/fixture-first"));
    let first = process::environment("");
    assert(find(first[..], "HOME=/fixture-first\0") >= 0);
    assert(setenv("ASTER_HOME", "/fixture-second"));
    let restarted = process::environment("");
    assert(find(restarted[..], "HOME=/fixture-second\0") >= 0);
    assert(find(restarted[..], "HOME=/fixture-first\0") < 0);
}
