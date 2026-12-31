namespace config;
import std;
import .config_paths;
import math;
import os;
import path;
import json;
import .value;
import .acl;
import .headless;
import .connectors;
import .contract;
import .policy;
import .capability;
import .connection;
import .store;
import text.unicode;

const DEFAULT_OBSERVATION_ENTRIES = 50000;
const TEMPLATE = """
# 设置 api_key 或 env("KEY_NAME") 后使用。
default_model = "deepseek/deepseek-flash"
providers "zhipu" {
  base_url = "https://open.bigmodel.cn/api/paas/v4"
  api_key = "替换为你的密钥"
  models "glm-5.3" { name = "GLM-5.3" }
  models "glm-5.3-flash" { name = "GLM-5.3-Flash" }
}
providers "deepseek" {
  base_url = "https://api.deepseek.com"
  api_key = "替换为你的密钥"
  models "deepseek-flash" { name = "DeepSeek Flash" }
  models "deepseek-v4-pro" { name = "DeepSeek V4 Pro" }
}

""";

struct Provider {
    id: u8[..256] = "",
    url: u8[..1984] = "",
    key: u8[..8192] = "",
    protocol: u8[..64] = "",
    headers: u8[..4096] = "",
    session_header: u8[..128] = "",
    trailing_slashes: i64 = 0,
    invalid: bool = false,
    unavailable: bool = false,
    quark_account: bool = false,
    imported: bool = false,
}

struct Model {
    provider: i64 = 0,
    id: u8[..1024] = "",
    name: u8[..512] = "",
    headers: u8[..4096] = "",
    session_header: u8[..128] = "",
    url: u8[..1984] = "",
    key: u8[..8192] = "",
    has_key: bool = false,
    invalid: bool = false,
    context: i64 = 0,
    max_output: i64 = 0,
    control: Control = Control { .. },
    discovery: i64 = 0,
    discovery_thread: i64 = 0,
    reported_context: bool = false,
    image: bool = false,
    text_only: bool = false,
}

enum ImportIssue { None, Credentials, Client, Models, Version, Conflict, Disabled }

struct ImportFailure {
    source: u8[..16] = "",
    issue: ImportIssue,
}

fn import_code(issue: ImportIssue) -> const u8[:] {
    if issue == .Credentials { return "credentials_unavailable"; }
    if issue == .Client { return "client_unavailable"; }
    if issue == .Models { return "models_unavailable"; }
    if issue == .Version { return "version_unavailable"; }
    if issue == .Conflict { return "provider_conflict"; }
    if issue == .Disabled { return "disabled"; }
    return "";
}

struct Imports {
    cursor: bool = false,
    grok: bool = false,
    codex: bool = false,
    quark: bool = false,
}

fn env_flag(key: const u8[:]) -> bool {
    var value: u8[>..] = [];
    if !env(key, value) { return false; }
    to_lower(value[..]);
    let flag = trim(value[..]);
    return flag == "1" || flag == "yes" || flag == "true" || flag == "on";
}

// Account isolation removes inherited credentials and account homes from ACP
// child processes. Keep this list closed so new environment variables do not
// become an implicit credential channel.
fn strict_isolation_env_key(key: const u8[:]) -> bool {
    for name in [
        "TOWORK_HOME", "TOWORK_ACL", "ASTER_STATE_HOME",
        "ASTERX_HOME", "CODEX_HOME", "ASTER_GROK_HOME", "GROK_HOME",
        "ASTER_CURSOR_HOME", "CURSOR_HOME", "ASTER_CURSOR_TOKEN_FILE",
        "ASTER_QUARK_CDP_URL", "ASTER_PREFER_QUARK", "CURSOR_API_ENDPOINT",
        "ASTER_CONFIG", "ASTER_LOG_FILE", "ASTER_LOG_DIR",
        "ASTER_API_KEY", "TOWORK_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY", "XAI_API_KEY", "DEEPSEEK_API_KEY", "KIMI_API_KEY",
        "MOONSHOT_API_KEY", "OPENROUTER_API_KEY", "MINIMAX_API_KEY", "ZHIPU_API_KEY",
        "GROQ_API_KEY", "TOGETHER_API_KEY", "AZURE_OPENAI_API_KEY",
        "HOME", "USERPROFILE", "NODE_EXTRA_CA_CERTS", "ASTER_STRICT_ISOLATION",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"
    ] { if key == name { return true; } }
    return false;
}

fn opt_in(imports: Imports&, name: const u8[:]) -> bool {
    if name == "cursor" { imports.cursor = true; }
    else if name == "grok" { imports.grok = true; }
    else if name == "codex" { imports.codex = true; }
    else if name == "quark" { imports.quark = true; }
    else { return false; }
    return true;
}

fn cli_accounts(imports: Imports&, list: const u8[:]) -> bool {
    if list.len == 0 || list[list.len - 1] == ',' { return false; }
    for raw in split(list, ',') { if !opt_in(imports, trim(raw)) { return false; } }
    return true;
}

fn account_list(input: acl::Scanner&, imports: Imports&) -> bool {
    if acl::next(input).tag != '[' { return false; }
    var separator = false;
    loop {
        let token = acl::next(input);
        if token.tag == ']' { return true; }
        if separator {
            if token.tag != ',' { return false; }
            separator = false;
            continue;
        }
        var name: u8[>..] = [];
        if token.tag != 's' || !acl::string_value(token, name) || !opt_in(imports, name) { return false; }
        separator = true;
    }
}

struct MemoryOptions {
    extract: bool = true,
    max_items: i64 = 5,
    max_chars: i64 = 8000,
}

root struct Catalog {
    headless: Headless = Headless { .. },
    imports: Imports = Imports { .. },
    import_failures: ImportFailure[>..] = [],
    suites: contract::Suite[>..] = [],
    connectors: connector::Declaration[>..] = [],
    providers: Provider[>..] = [],
    models: Model[>..] = [],
    preferred: u8[>..] = [],
    effort: u8[..16] = "",
    memory_dir: u8[>..] = [],
    skill_dirs: u8[>..] = [],
    agent_dirs: u8[>..] = [],
    local_skills: u8[>..] = [],
    local_agents: u8[>..] = [],
    memory: MemoryOptions = MemoryOptions { .. },
    sessions_dir: u8[..4096] = "",
    error: u8[>..] = [],
    first_run: bool = false,
    withheld: i64 = 0,
    dropped: u8[>..] = [],
    configured_only: bool = false,
    deny_imports: bool = false,
    strict_isolation: bool = false,
    semantic: bool = false,
    desktop: bool = false,
    max_tool_rounds: i64 = 0,
    observation_entries: i64 = DEFAULT_OBSERVATION_ENTRIES,
    current: i64 = -1,
}

fn enable_strict_isolation(cat: Catalog&) {
    cat.strict_isolation = true;
    cat.deny_imports = true;
    cat.imports = Imports { .. };
}

fn clean(s: const u8[:]) -> bool {
    for c in s { if c < 32 || c == 127 { return false; } }
    return true;
}

fn configured(p: const Provider&) -> bool {
    return !p.unavailable && (p.quark_account || (trim(p.key[..]).len > 0 && p.key[..] != "替换为你的密钥"));
}

fn headers(input: acl::Scanner&, target: u8[..4096]&, trusted: bool) -> bool {
    if acl::next(input).tag != '{' { return false; }
    loop {
        let field = acl::next(input);
        if field.tag == '}' { return true; }
        if field.tag == ',' { continue; }
        var key: u8[>..] = [];
        if !acl::string_value(field, key) || !header_name(key) { return false; }
        to_lower(key[..]);
        let op = acl::next(input);
        if op.tag != '=' && op.tag != ':' { return false; }
        var val: u8[>..] = [];
        if !acl::scalar(input, trusted, val) || !clean(val) { return false; }
        if trusted && !write_header(target, key, val) { return false; }
    }
}

fn read_limits(input: acl::Scanner&, cat: Catalog&, model: i64) -> bool {
    if acl::next(input).tag != '{' { return false; }
    loop {
        let key = acl::next(input);
        if key.tag == '}' { return true; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' || acl::next(input).tag != '=' { return false; }
        var text: u8[>..] = [];
        if !acl::scalar(input, false, text) { return false; }
        if key.raw != "context" && key.raw != "output" { continue; }
        let n, ok = parse_int(text);
        if !ok || n < 0 {
            format(cat.error, "Invalid limit.", key.raw, " for model ", model_id(cat, model)[..], ". Expected a non-negative integer.");
            return false;
        }
        // Historical Desktop configs and UI defaults serialize an unspecified
        // window as 0. Keep negative values fail-closed.
        if n == 0 { continue; }
        if key.raw == "context" { cat.models[model].context = n; } else { cat.models[model].max_output = n; }
    }
}

fn modalities(input: acl::Scanner&, model: Model&) -> bool {
    if acl::next(input).tag != '{' { return false; }
    loop {
        let key = acl::next(input);
        if key.tag == '}' { return true; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' || acl::next(input).tag != '=' || acl::next(input).tag != '[' { return false; }
        var image = false;
        var known = false;
        loop {
            let field = acl::next(input);
            if field.tag == ']' { break; }
            if field.tag == ',' { continue; }
            var name: u8[>..] = [];
            if !acl::string_value(field, name) { return false; }
            known = true;
            if name[..] == "image" { image = true; }
        }
        if key.raw == "input" { model.text_only = known && !image; }
    }
}

fn provider_block(input: acl::Scanner&, cat: Catalog&, p: i64, trusted: bool) -> bool {
    var model: i64 = -1;
    loop {
        let field = acl::next(input);
        if field.tag == '}' {
            if model < 0 { return true; }
            model = -1;
            continue;
        }
        if field.tag == ',' { continue; }
        if field.tag != 'w' { return false; }
        var op = acl::next(input);
        if op.tag == 's' {
            var label: u8[>..] = [];
            if !acl::string_value(op, label) || label.len == 0 || !clean(label) { return false; }
            if acl::next(input).tag != '{' { return false; }
            if field.raw == "models" && model < 0 {
                model = declare_model(cat, p, label);
                if model < 0 { return false; }
            } else if !acl::group(input, '{') { return false; }
            continue;
        }
        if op.tag == '{' {
            if !acl::group(input, '{') { return false; }
            continue;
        }
        if op.tag == '+' { op = acl::next(input); }
        if op.tag != '=' { return false; }
        var s: u8[>..] = [];
        if model >= 0 && field.raw == "modalities" {
            if !modalities(input, cat.models[model]) { return false; }
            continue;
        }
        if model >= 0 && (field.raw == "reasoning_control" || field.raw == "reasoningControl") {
            if !read_control(input, cat.models[model].control) { return false; }
            continue;
        }
        if model >= 0 && field.raw == "limit" {
            if !read_limits(input, cat, model) { return false; }
            continue;
        }
        if field.raw == "headers" {
            if model >= 0 {
                if !headers(input, cat.models[model].headers, trusted) { return false; }
            } else if !headers(input, cat.providers[p].headers, trusted) { return false; }
            continue;
        }
        // Host ACLs may bind either half of the connection through env().
        // A repository layer must never resolve host environment values.
        if !acl::scalar(input, trusted && (api_field(field.raw) || url_field(field.raw)), s) { return false; }
        if session_field(field.raw) {
            if !header_name(s) { return false; }
            if model >= 0 {
                cat.models[model].session_header.clear();
                cat.models[model].session_header.append(s[..]);
            } else {
                cat.providers[p].session_header.clear();
                cat.providers[p].session_header.append(s[..]);
            }
            continue;
        }
        if api_field(field.raw) {
            if s.len > 8192 || !clean(s) { return false; }
            if trusted {
                if model >= 0 {
                    cat.models[model].key.clear();
                    cat.models[model].key.append(s[..]);
                    cat.models[model].has_key = true;
                } else {
                    cat.providers[p].key.clear();
                    cat.providers[p].key.append(s[..]);
                }
            }
            continue;
        }
        if url_field(field.raw) {
            if s.len > 1984 || !clean(s) || (!starts_with(s[..], "https://") && !starts_with(s[..], "http://")) { return false; }
            let original = s.len;
            while s.len > 0 && s[s.len - 1] == '/' { s.pop(); }
            if model >= 0 {
                cat.models[model].url.clear();
                cat.models[model].url.append(s[..]);
            } else {
                cat.providers[p].url.clear();
                cat.providers[p].url.append(s[..]);
                cat.providers[p].trailing_slashes = original - s.len;
            }
            continue;
        }
        if model >= 0 {
            if field.raw == "attachment" { cat.models[model].image = s[..] == "true"; }
            if field.raw == "name" {
                if s.len > 512 || !clean(s) { return false; }
                cat.models[model].name.clear();
                cat.models[model].name.append(s[..]);
            }
            if field.raw == "context_window" || field.raw == "max_tokens" || field.raw == "max_output_tokens" ||
                field.raw == "maxTokens" || field.raw == "contextTokens" {
                let n, ok = parse_int(s);
                if !ok || n < 1 { return false; }
                if field.raw == "context_window" || field.raw == "contextTokens" { cat.models[model].context = n; }
                else { cat.models[model].max_output = n; }
            } else if !known_attribute(field.raw, true) { cat.models[model].invalid = true; }
        } else if field.raw == "protocol" {
            if s.len > 64 || !clean(s) { return false; }
            if protocol_name(s).len == 0 && s[..] != "responses" { cat.providers[p].invalid = true; }
            cat.providers[p].protocol.clear();
            cat.providers[p].protocol.append(s[..]);
        } else { cat.providers[p].invalid = true; }
    }
}

fn workspace_retrieval(input: acl::Scanner&, cat: Catalog&) -> bool {
    var enabled = false;
    var local = false;
    loop {
        let key = acl::next(input);
        if key.tag == '}' { cat.semantic = enabled && local; return true; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' { return false; }
        let op = acl::next(input);
        if op.tag == '{' {
            if !acl::group(input, '{') { return false; }
            if key.raw == "local_cpu" { local = true; }
        } else {
            var data: u8[>..] = [];
            if op.tag != '=' || !acl::scalar(input, false, data) { return false; }
            if key.raw == "enabled" { enabled = data[..] == "true"; }
        }
    }
}

fn memory_options(input: acl::Scanner&, options: MemoryOptions&) -> bool {
    loop {
        let key = acl::next(input);
        if key.tag == '}' { return true; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' { return false; }
        let op = acl::next(input);
        if op.tag == '{' {
            if !acl::group(input, '{') { return false; }
            continue;
        }
        var arg: u8[>..] = [];
        if op.tag != '=' || !acl::scalar(input, false, arg) { return false; }
        if key.raw == "llm_extraction" || key.raw == "llmExtraction" {
            if arg[..] != "true" && arg[..] != "false" { return false; }
            options.extract = arg[..] == "true";
        }
        let items = key.raw == "llm_extraction_max_items" || key.raw == "llmExtractionMaxItems";
        if items || key.raw == "llm_extraction_max_input_chars" || key.raw == "llmExtractionMaxInputChars" {
            let n, valid = parse_int(arg);
            if !valid || n < 0 { return false; }
            if items { options.max_items = clamp(n, 1, 10); }
            else { options.max_chars = clamp(n, 1, 64000); }
        }
    }
}

fn skill_paths(input: acl::Scanner&, paths: u8[>..]&, append: bool) -> bool {
    if acl::next(input).tag != '[' { return false; }
    if !append { paths.clear(); }
    var separator = false;
    loop {
        let item = acl::next(input);
        if item.tag == ']' { return true; }
        if separator {
            if item.tag != ',' { return false; }
            separator = false;
            continue;
        }
        var file: u8[>..] = [];
        if item.tag != 's' || !acl::string_value(item, file) || !clean(file) || file.len == 0 || file.len > 4096 ||
            file.len + paths.len + 1 > 65536 { return false; }
        if paths.len > 0 { paths.push('\n'); }
        paths.append(file);
        separator = true;
    }
}

fn parse(source: const u8[:], cat: Catalog&, trusted: bool) -> bool {
    var input = acl::Scanner { source: source, .. };
    loop {
        let field = acl::next(input);
        if field.tag == 0 { return true; }
        if field.tag == ',' { continue; }
        if field.tag != 'w' { return false; }
        if !trusted { cat.withheld = cat.withheld | authority_key(field.raw); }
        var op = acl::next(input);
        let adding = op.tag == '+';
        if adding { op = acl::next(input); }
        if op.tag == '=' {
            if field.raw == "skill_dirs" || field.raw == "skillDirs" {
                if !trusted {
                    if !skill_paths(input, cat.local_skills, adding) { return false; }
                } else if !skill_paths(input, cat.skill_dirs, adding) { return false; }
                continue;
            }
            if field.raw == "agent_dirs" || field.raw == "agentDirs" {
                if !trusted {
                    if !skill_paths(input, cat.local_agents, adding) { return false; }
                } else if !skill_paths(input, cat.agent_dirs, adding) { return false; }
                continue;
            }
            if trusted && field.raw == "import_accounts" {
                if !account_list(input, cat.imports) { return false; }
                continue;
            }
            var s: u8[>..] = [];
            if !acl::scalar(input, false, s) { return false; }
            if trusted && field.raw == "reasoning_effort" {
                if !set_effort(cat.effort, s) { return false; }
            }
            if trusted && field.raw == "workspace_observation_entries" {
                let limit, ok = parse_int(s);
                if !ok || limit < DEFAULT_OBSERVATION_ENTRIES || limit > 200000 { return false; }
                cat.observation_entries = limit;
            }
            if trusted && field.raw == "max_tool_rounds" {
                let limit, ok = parse_int(s);
                if !ok || limit < 0 { return false; }
                cat.max_tool_rounds = min(limit, 4294967295);
            }
            if trusted && (field.raw == "sessions_dir" || field.raw == "sessionsDir") {
                if !clean(s) || s.len > 4000 || s.len == 0 { return false; }
                cat.sessions_dir.clear();
                cat.sessions_dir.append(s[..]);
            }
            if trusted && (field.raw == "memory_dir" || field.raw == "memoryDir") {
                if !clean(s) || s.len > 4096 { return false; }
                cat.memory_dir.clear();
                cat.memory_dir.append(s[..]);
            }
            if field.raw == "default_model" {
                if s.len > 1281 || !clean(s) { return false; }
                cat.preferred.clear();
                cat.preferred.append(s[..]);
            }
            continue;
        }
        var label: u8[>..] = [];
        if op.tag == 's' {
            if !acl::string_value(op, label) { return false; }
            op = acl::next(input);
        }
        if op.tag != '{' { return false; }
        if trusted && field.raw == "verification_contract" {
            if !contract::parse(input, label, cat.suites) { return false; }
            continue;
        }
        if field.raw == "search" && trusted {
            if !search_options(input, cat.headless) { return false; }
            continue;
        }
        if field.raw == "memory" && trusted {
            if !memory_options(input, cat.memory) { return false; }
            continue;
        }
        if field.raw == "workspace_retrieval" && trusted {
            if !workspace_retrieval(input, cat) { return false; }
            continue;
        }
        if field.raw == "mcp_servers" {
            var declaration = input;
            if !acl::group(input, op.tag) { return false; }
            var field_error: u8[>..] = [];
            if !connector::parse_detail(declaration, label, trusted, cat.connectors, field_error) {
                if trusted {
                    format(cat.error, "Invalid or unsupported mcp_servers field '", field_error[..], "' in server '", label[..], "'");
                    return false;
                }
            }
            continue;
        }
        if field.raw != "providers" {
            if !acl::group(input, op.tag) { return false; }
            continue;
        }
        if label.len == 0 || label.len > 256 || !clean(label) || contains(label[..], '/') { return false; }
        var index = provider_number(cat, label);
        if index < 0 {
            if cat.providers.len >= 512 { return false; }
            var p = Provider { .. };
            p.id.append(label[..]);
            cat.providers.push(p);
            index = cat.providers.len - 1;
        }
        if !provider_block(input, cat, index, trusted) { return false; }
    }
}

// Keep the catalog's declared value intact. Session accounting resolves
// an omitted window, while the model picker distinguishes it from an ACL limit.
fn window(m: const Model&) -> i64 {
    var start = 0;
    for c, i in m.id { if c == '/' || c == ':' { start = i + 1; } }
    var id = str(trim(m.id[start..]));
    to_lower(id[..]);
    var known = 0;
    for name in ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp",
                 "deepseek-v4.1-flash", "deepseek-v4-pro"] {
        if name == id[..] { known = 1000000; }
    }
    for name in ["kimi-k3.1-pro", "k3.1-pro", "kimi-k3.1-pro-highspeed", "k3.1-pro-highspeed"] {
        if name == id[..] { known = 1048576; }
    }
    return policy::model_window(m.context, known);
}

fn usage_percent(used: i64, total: i64) -> i64 {
    if total <= 0 || used <= 0 { return 0; }
    if used >= total { return 100; }
    let ratio = (used as! f64) / total;
    return floor(ratio * 100.0 + 0.5) as i64;
}

fn window_error(m: const Model&) -> u8[>..] {
    let capacity = window(m);
    if policy::hostable(capacity) { return str(""); }
    return str("Invalid session configuration for 'limit.context': context_window_unhostable: the declared context window (",
        capacity, " tokens) is              smaller than the harness prompt floor (12288); raise the model's limit.context ",
        "(and the serving backend's max context) or pick a model with a larger window");
}

fn model_id(cat: const Catalog&, i: i64) -> u8[>..] {
    let m = cat.models[i];
    return str(cat.providers[m.provider].id[..], "/", m.id[..]);
}

fn model_label(cat: const Catalog&, i: i64) -> u8[>..] {
    let m = cat.models[i];
    let provider = cat.providers[m.provider].id;
    let imported = provider[..] == "grok" || provider[..] == "cursor" || provider[..] == "codex";
    return str(provider[..], if imported { " · " } else { "/" }, if m.name.len > 0 { m.name[..] } else { m.id[..] });
}

fn visible(cat: const Catalog&, i: i64) -> bool {
    let p = cat.models[i].provider;
    if cat.providers[p].unavailable || cat.providers[p].invalid || cat.models[i].invalid { return false; }
    if cat.configured_only && !configured(connection(cat.providers[p], cat.models[i])) { return false; }
    for other in p + 1..cat.providers.len {
        if cat.providers[other].id[..] == cat.providers[p].id[..] { return false; }
    }
    return true;
}

fn lookup(cat: const Catalog&, id: const u8[:]) -> i64 {
    for i in cat.models.len {
        if visible(cat, i) && model_id(cat, i)[..] == id { return i; }
    }
    return -1;
}

fn select_default(cat: Catalog&) {
    cat.current = lookup(cat, cat.preferred);
    if cat.current < 0 {
        for i in cat.models.len {
            if visible(cat, i) { cat.current = i; return; }
        }
    }
}

fn credential_source(p: const Provider&, m: const Model&) -> const u8[:] {
    return if p.imported && !m.has_key && p.id.len > 0 { p.id[..] } else { "configured" };
}

fn request_host(p: const Provider&, m: const Model&) -> u8[>..] {
    let conn = connection(p, m);
    return str(if protocol_of(conn) == "codex" { "chatgpt.com" } else { service_host(conn.url) });
}

fn service_host(raw: const u8[:]) -> const u8[:] {
    let sep = find(raw, "://");
    if sep < 0 { return ""; }
    let scheme = raw[..sep];
    if scheme != "http" && scheme != "https" && scheme != "ws" && scheme != "wss" { return ""; }
    let rest = raw[sep + 3..];
    var end = rest.len;
    for ch, i in rest {
        if ch == '/' || ch == '?' || ch == '#' { end = i; break; }
    }
    let authority = rest[..end];
    if authority.len == 0 || contains(authority, '@') { return ""; }
    if authority[0] == '[' {
        let close = find(authority, "]");
        if close <= 1 { return ""; }
        return authority[..close + 1];
    }
    let colon = find(authority, ":");
    return if colon >= 0 { authority[..colon] } else { authority };
}

fn state(cat: const Catalog&, selected: i64, effort: const u8[:] = "") -> u8[>..] {
    var result = str("{\"currentModelId\":");
    if selected >= 0 { json::format_string(result, model_id(cat, selected)); }
    else { result.append("\"\""); }
    result.append(",\"availableModels\":[");
    var first = true;
    for i in cat.models.len {
        if !visible(cat, i) { continue; }
        if !first { result.push(','); }
        first = false;
        let m = cat.models[i];
        let p = cat.providers[m.provider];
        let conn = connection(p, m);
        let source = if p.imported && !m.has_key { p.id[..] } else { "" };
        result.append("{\"modelId\":");
        json::format_string(result, model_id(cat, i));
        result.append(",\"name\":");
        let provider = p.id;
        json::format_string(result, model_label(cat, i));
        result.append(",\"description\":");
        if source == "grok" { json::format_string(result, "Imported Legacy CLI account"); }
        else if source == "cursor" { json::format_string(result, "Logged-in Cursor account"); }
        else if source == "codex" { json::format_string(result, "Logged-in Codex account"); }
        else if source == "quark" { json::format_string(result, "Logged-in Quark browser"); }
        else { json::format_string(result, str("From Aster ACL provider ", provider[..])); }
        result.append(",\"_meta\":");
        let host = if protocol_of(conn) == "codex" { "chatgpt.com" } else { service_host(conn.url) };
        control_meta(result, m.control, m.discovery, m.context, m.reported_context, m.image,
            if selected == i { effort } else { "" },
            if source.len > 0 { source } else { "configured" }, host);
        result.push('}');
    }
    result.push(']');
    if cat.strict_isolation { result.append(",\"accountImportPolicy\":\"isolated\""); }
    else if !cat.deny_imports && cat.import_failures.len > 0 {
        result.append(",\"accountImportErrors\":{");
        for failure, i in cat.import_failures {
            if i > 0 { result.push(','); }
            json::format_key(result, failure.source);
            json::format_string(result, import_code(failure.issue));
        }
        result.push('}');
    }
    result.push('}');
    return result;
}

fn load_file(cat: Catalog&, file: const u8[:], trusted: bool) -> bool {
    var source: u8[>..] = [];
    if !store::read_bounded(file, 1048576, source) || !unicode::valid_utf8(source) { return false; }
    if parse(source, cat, trusted) { return true; }
    if trusted && cat.error.len > 0 { format(cat.error, " File: ", file); }
    return false;
}

fn admit_dirs(workspace: const u8[:], dirs: const u8[:], accepted: u8[>..]&, dropped: u8[>..]&) {
    for dir in split(dirs, '\n') {
        if dir.len == 0 { continue; }
        var up = false;
        for segment in split(dir, '/') {
            for part in split(segment, '\\') { if part == ".." { up = true; } }
        }
        let file = if path::is_abs(dir) { str(dir) } else { join_path(workspace, dir) };
        var resolved: u8[>..] = [];
        if up || !realpath(file, resolved) || !clean(resolved) || stat_kind(resolved, false) != 2 ||
            !starts_with(resolved[..], workspace) || (resolved.len > workspace.len && !contains("/\\", resolved[workspace.len])) ||
            accepted.len + resolved.len + 1 > 65536 {
            if dropped.len > 0 { dropped.push(','); }
            json::format_string(dropped, dir);
            continue;
        }
        if accepted.len > 0 { accepted.push('\n'); }
        accepted.append(resolved[..]);
    }
}

fn workspace_acl(workspace: const u8[:]) -> u8[>..] {
    var dir = workspace;
    while dir.len > 0 {
        let local = join_path(dir, ".aster/config.acl");
        if stat_kind(local, false) == 1 { return local; }
        let parent = path::dir(dir);
        if parent.len >= dir.len || parent == "." { break; }
        dir = parent;
    }
    return [];
}

fn load(cat: Catalog&, workspace: const u8[:], config_file: const u8[:], overlays: u8[][>..]&) {
    var file = str(config_file);
    if file.len == 0 { env("ASTER_CONFIG", file); }
    // An explicit --config or ASTER_CONFIG suppresses repository layers.
    var local: u8[>..] = [];
    if file.len == 0 {
        local = workspace_acl(workspace);
        let dir = join_path(home(), ".aster");
        file.append(join_path(dir, "config.acl"));
        if !file_exists(file) {
            if local.len > 0 {
                var untrusted = Catalog { .. };
                if load_file(untrusted, local, false) && untrusted.providers.len > 0 {
                    format(cat.error, "Model ", untrusted.preferred[..], " cannot start because workspace providers are untrusted. Configure ~/.aster/config.acl or ASTER_CONFIG.");
                    return;
                }
            }
            if !os::make_dir_all(dir) || stat_kind(file, false) > 0 || !write_file_atomic(file, TEMPLATE) {
                cat.error.append("Could not create ~/.aster/config.acl");
                return;
            }
            chmod(file, 384);
            cat.first_run = true;
        }
    }
    if !load_file(cat, file, true) {
        if cat.error.len == 0 { format(cat.error, "Cannot read trusted model configuration. File: ", file); }
        return;
    }
    var canonical: u8[>..] = [];
    var config_root: u8[>..] = [];
    if local.len > 0 && realpath(local, canonical) && realpath(file, config_root) && canonical[..] == local[..] && canonical[..] != config_root[..] {
        var extra = Catalog { .. };
        if load_file(extra, local, false) {
            cat.withheld = extra.withheld;
            admit_dirs(workspace, extra.local_skills, cat.local_skills, cat.dropped);
            admit_dirs(workspace, extra.local_agents, cat.local_agents, cat.dropped);
            if extra.preferred.len > 0 && lookup(cat, extra.preferred) >= 0 {
                cat.preferred.clear();
                cat.preferred.append(extra.preferred[..]);
            }
            for item in extra.connectors {
                var duplicate = false;
                for existing in cat.connectors { if existing.name == item.name { duplicate = true; } }
                if !duplicate && cat.connectors.len < 64 { cat.connectors.push(copy(item)); }
            }
        }
    }
    for overlay in overlays {
        if !load_file(cat, overlay, true) {
            if cat.error.len == 0 { cat.error.append("Invalid trusted configuration overlay"); }
            return;
        }
    }
    if cat.strict_isolation { cat.deny_imports = true; }
    if cat.deny_imports { cat.imports = Imports { .. }; }
    var selected: u8[>..] = [];
    if env("ASTER_DEFAULT_MODEL", selected) && selected.len > 0 {
        cat.preferred.clear();
        cat.preferred.append(selected[..]);
    }
    select_default(cat);
}
