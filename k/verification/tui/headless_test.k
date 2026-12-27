import std;
import os;
import aster_cli.tool_upgrade;
import aster_os.active_paths;
import json;
import aster_acp_client;
import aster_cli;
import aster_core.catalog;
import aster_cli.completions;
import aster_cli.disk_size;
import aster_cli.leader_command;
import aster_cli.memory_key;
import aster_cli.trace_archive;
import aster_cli.update_command;
import aster_cli.tool_version;
import aster_cli.tool_record;
import aster_os.leader_pipe;
import aster_cli.auth_cache;
import aster_cli.login_flow;
import aster_cli.command_args;
import aster_cli.plugin_install;
import aster_os.winargv;
import aster_cli.update_install;
import aster_core.config_paths;
import aster_cli.use_catalog;
import aster_cli.tool_metadata;
import aster_cli.tool_payload;
import aster_cli.tool_release;
import aster_cli.node_signature;
import aster_cli.node_archive;
import archive.tar;
import archive.zip;
import compress.gzip;
import aster_cli.tool_store;
import aster_os;

fn test_web_tools_are_filtered_from_both_catalogs_and_dispatch() {
    var host = tools::HostFeatures { .. };
    for responses in [false, true] {
        host.disable_web_search = false;
        let enabled = tools::schemas(responses, false, 0, "", host);
        assert(find(enabled, "\"web_search\"") >= 0 && find(enabled, "\"web_fetch\"") >= 0);
        host.disable_web_search = true;
        let filtered = tools::schemas(responses, false, 0, "", host);
        assert(find(filtered, "\"web_search\"") < 0 && find(filtered, "\"web_fetch\"") < 0);
        assert(find(filtered, "\"download\"") >= 0);
    }
    host.tool_scope = "\nweb_search\nweb_fetch\ndownload";
    assert(!tools::permitted(host, "web_search") && !tools::permitted(host, "web_fetch"));
    assert(tools::permitted(host, "download") && !tools::permitted(host, "shell"));
}

fn test_launch_tool_filter_limits_both_catalogs_and_child_calls() {
    var host = tools::HostFeatures { .. };
    assert(tools::select_tools(host.selection, "read_file,write_file,Agent", false));
    assert(tools::select_tools(host.selection, "write,Agent(explore, plan)", true));
    assert(tools::permitted(host, "read") && !tools::permitted(host, "write"));
    assert(!tools::permitted(host, "bash") && tools::permitted(host, "task"));
    assert(tools::listed(host.selection.workers, "explore") && !tools::listed(host.selection.workers, "review"));
    for responses in [true, false] {
        for child in [true, false] {
            let schemas = tools::schemas(responses, child, 0, "", host);
            assert(find(schemas, "\"read\"") >= 0 && find(schemas, "\"write\"") < 0);
            assert(find(schemas, "\"bash\"") < 0 && find(schemas, "\"explore\"") < 0);
            if !child { assert(find(schemas, "\"review\"") >= 0); }
        }
    }
    host.tool_scope = "\nwrite\n";
    assert(!tools::permitted(host, "read") && !tools::permitted(host, "write"));
}

fn test_profile_aliases_and_fork_operation_scope() {
    assert(acpclient::profile_name(" READONLY ")[..] == "read-only");
    assert(acpclient::profile_name("none")[..] == "off" && acpclient::profile_name("")[..] == "off");
    assert(acpclient::profile_name("DevBox")[..] == "devbox");
    assert(acpclient::profile_name("Custom-1")[..] == "custom-1");
    var client = acpclient::Client { session: "parent", paired: true, aster: true, .. };
    assert(!acpclient::can_operate(client, .Page) && !acpclient::can_operate(client, .Prefix));
    client.startup_fork = true;
    assert(acpclient::can_operate(client, .Page) && acpclient::can_operate(client, .Prefix));
    assert(!acpclient::can_operate(client, .Delete) && !acpclient::can_operate(client, .Question));
    client.paired = false;
    assert(!acpclient::can_operate(client, .Page));
}

fn test_exec_native_path_and_argument_roundtrip() {
    let raw = "C:\\program files\\tool.exe\0\0中文\0a\\\"b\0trail\\\0\0";
    assert(winargv::line(raw, false, 5)[..] == "\"C:\\program files\\tool.exe\" \"\" \"中文\" \"a\\\\\\\"b\" \"trail\\\\\"");
    assert(winargv::line(raw, false, 4).len == 0 && winargv::line(raw, false).len == 0);
    let path = "project with spaces/工具/🌏";
    let bytes = duplex::path_bytes(path);
    var decoded: u8[>..] = [];
    assert(duplex::decode_path(bytes, decoded) && decoded[..] == path);
}

fn test_headless_cache_is_counted_once() {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let data, error = json::parse("""{"inputTokens":27,"cachedReadTokens":12,"cacheCreationTokens":3,"outputTokens":10,"numTurns":2,"costIsPartial":true}""", nodes, strings);
    assert(error.len == 0);
    let usage = cli::read_usage(data);
    assert(usage.input == 12 && usage.cached == 12 && usage.written == 3);
    assert(usage.turns == 2 && usage.output == 10 && usage.partial);
}

fn test_headless_absent_usage() {
    let usage = cli::read_usage(null);
    assert(usage.input == 0 && usage.turns == 0 && usage.output == 0);
}

fn test_reserved_commands_never_become_prompts() {
    assert(cli::reserved("use") && cli::reserved("workspace") && cli::reserved("disk-usage"));
    assert(!cli::reserved("use the workspace"));
}

fn test_command_paths_include_hidden_aliases_without_publishing_them() {
    let root = grammar::COMMANDS[0];
    let tree = grammar::COMMANDS[grammar::child_index(root, "worktree")];
    let gc = grammar::child_index(tree, "gc");
    assert(gc >= 0 && grammar::child_index(tree, "prune") == gc);
    assert(grammar::child_index(root, "prune") < 0);
    var out: u8[>..] = [];
    clihelp::render(out, tree, true);
    assert(find(out, "  gc ") >= 0 && find(out, "alias: prune") < 0);
    assert(find(out, "[alias: ls]") >= 0);
}

fn test_help_and_completion_use_the_same_command_declarations() {
    var long: u8[>..] = [];
    var short: u8[>..] = [];
    clihelp::render(long, grammar::COMMANDS[0], true);
    clihelp::render(short, grammar::COMMANDS[0], false);
    assert(find(long, "Possible values:\n          - plain\n") >= 0);
    assert(find(short, "[possible values: plain, json, streaming-json, streaming-messages-json]") >= 0);
    var out: u8[>..] = [];
    completion::zsh(out);
    assert(find(out, "'::prompt -- ") < 0 && find(out, "case $line[1] in") > 0);
    assert(find(out, "_aster__worktree__gc_commands()") > 0);
}

fn test_stream_status_preserves_interrupt_and_downstream_close() {
    assert(cli::output_code(-1) == 0);
    assert(cli::output_code(130) == 130);
    assert(cli::output_code(0) == 0);
}

fn test_memory_origin_selects_the_same_workspace_across_clones() {
    let ssh = memorycmd::workspace_key("/first/repo", "git@github.com:kense-labs/ktui.git");
    let https = memorycmd::workspace_key("/second/repo", "https://github.com/kense-labs/ktui.git");
    assert(ssh[..] == "ktui-f55016cd" && https[..] == ssh[..]);
    assert(memorycmd::workspace_key("/first/repo", "")[..] != memorycmd::workspace_key("/second/repo", "")[..]);
}

fn test_update_order_and_unsigned_component_bounds() {
    var current = pairupdate::Version { .. };
    var candidate = pairupdate::Version { .. };
    assert(pairupdate::version("1.9.99", current) && pairupdate::version("1.10.0", candidate));
    assert(pairupdate::newer(candidate, current) && !pairupdate::newer(current, candidate));
    assert(!pairupdate::newer(current, current));
    for invalid in ["0", "1.2", "1.2.3.4", "1.2.3.", "a.1.0", "4294967296.0.0", "-1.1.1"] {
        assert(!pairupdate::version(invalid, candidate));
    }
}

fn test_disk_report_units_and_saturation() {
    assert(diskusage::add(9223372036854775800, 15) == 9223372036854775807);
    assert(diskusage::size_text(1023)[..] == "1023 B" && diskusage::size_text(1024)[..] == "1.0 KB");
    assert(diskusage::size_text(1048575)[..] == "1.0 MB" && diskusage::size_text(-1)[..] == "-");
}

fn test_leader_pid_and_native_pipe_name() {
    assert(leadercmd::parse_pid("+0") == 0 && leadercmd::parse_pid("4294967295") == 4294967295);
    for invalid in ["4294967296", "1a", "-1", "+", ""] { assert(leadercmd::parse_pid(invalid) == -1); }
    assert(leaderpipe::name("C:\\repo\\h\\leader.sock")[..] == "\\\\.\\pipe\\grok-leader-bd5ca50ce6a0cd22");
    assert(leaderpipe::name("c:\\中文 路径\\.aster\\leader-7a.sock")[..] == "\\\\.\\pipe\\grok-leader-3f1d5bdfb54ebfc8");
    assert(leaderpipe::name("\\\\hub\\share\\root\\leader.sock")[..] == "\\\\.\\pipe\\grok-leader-368d43b92988d894");
    assert(leaderpipe::name("\\\\?\\D:\\x\\leader.sock")[..] == "\\\\.\\pipe\\grok-leader-bd9ef30d6e689319");
}

fn test_trace_collection_excludes_unrelated_files() {
    var first = tracearchive::Trace { .. };
    var last = tracearchive::Trace { .. };
    assert(tracearchive::recognize(first, "180-222.jsonl.1") && !first.dump);
    assert(tracearchive::recognize(last, "180-222-jemalloc-17.txt") && last.dump && last.seq == 17);
    assert(tracearchive::earlier(first, last));
    for name in ["180-222.jsonl.2", "180-x.jsonl", "x.jsonl", "1-2-jemalloc-a.txt", "1-4294967296.jsonl"] {
        var other = tracearchive::Trace { .. };
        assert(!tracearchive::recognize(other, name));
    }
}

fn test_account_store_requires_a_complete_unique_scope_and_auth_options_conflict() {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse("""{"one":{"auth_mode":"oidc","create_time":"2026-01-01T00:00:00Z","key":"sample","user_id":"u"}}""", nodes, strings);
    assert(error.len == 0 && account::valid_map(doc));
    let login = grammar::COMMANDS[grammar::child_index(grammar::COMMANDS[0], "login")];
    let args = cmdargs::Args { .. };
    let browser = cmdargs::match_arg(args, login, "--oauth", true);
    let device = cmdargs::match_arg(args, login, "--device-code", true);
    assert(browser > 0 && device > 0 && cmdargs::match_arg(args, login, "--device-auth", true) == device);
    assert(cmdargs::conflicts(grammar::option(browser), grammar::option(device)));
}

fn test_tool_subtraction_resolves_a_fresh_prefix_without_inheriting_bytes_from_its_base() {
    var versions: toolversion::Candidate[>..] = [];
    for name in ["2.78.9", "2.79.0", "3.2.1", "4.0.0-rc.1"] {
        var row = toolversion::Candidate { prerelease: toolversion::prerelease(name), .. };
        row.id = name;
        versions.push(row);
    }
    var aliases: toolversion::Alias[>..] = [];
    var major: u8[>..] = [];
    assert(toolversion::effective(versions, aliases, "sub-1:latest", major));
    assert(major[..] == "2" && toolversion::select_version(versions, major) == 1);
    var patch: u8[>..] = [];
    assert(toolversion::effective(versions, aliases, "sub-0.0.1:2.79.0", patch));
    assert(patch[..] == "2.78" && toolversion::select_version(versions, patch) == 0);
}

fn test_upgrade_preserves_precision_and_process_paths_stop_at_the_argument_count() {
    var major: u8[>..] = [];
    var minor: u8[>..] = [];
    assert(toolupgrade::bump("1", "v2.3.4", major) && major[..] == "2");
    assert(toolupgrade::bump("1.2", "v2.3.4", minor) && minor[..] == "2.3");
    var found: u8[>..] = [];
    var platform: u8[>..] = [];
    assert(host_os(platform));
    if platform[..] != "windows" {
        let records = "sh\0/aster-tools-check/uv\0/aster-tools-check/following\0";
        activepaths::unix_argv("/aster-tools-check", records, 2, found);
        assert(found[..] == "/aster-tools-check/uv\0");
        found.clear();
        activepaths::collect("/aster-tools-check", "/aster-tools-check-other/uv", found);
        assert(found.len == 0);
    }
}

fn test_update_rolls_back_all_promoted_files_when_the_last_rename_fails() {
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-update-", root));
    defer { os::remove_dir_all(root); }
    var pkg = pairinstall::Package { .. };
    pkg.stage = config::join_path(root, "stage");
    assert(make_dir(config::join_path(root, "embedding")) && make_dir_all(config::join_path(pkg.stage, "embedding")));
    for i in pairinstall::DEPLOY {
        let name = pairinstall::member(i, false);
        assert(write_file(config::join_path(root, name), str("installed-", i)));
        if i < 4 { assert(write_file(config::join_path(pkg.stage, name), str("new-", i))); }
    }
    var keep = false;
    assert(!pairinstall::promote(pkg, root, keep) && !keep);
    for i in pairinstall::DEPLOY {
        var raw: u8[>..] = [];
        assert(read_file(config::join_path(root, pairinstall::member(i, false)), raw));
        assert(raw[..] == str("installed-", i)[..]);
    }
}

fn test_tool_records_reject_unknown_duplicate_and_missing_fields_before_pruning() {
    for text in ["{\"paths\":[]}", "{\"schema\":\"v1\",\"paths\":[],\"extra\":true}",
                 "{\"schema\":\"v1\",\"paths\":[],\"paths\":[]}"] {
        var nodes: json::Node[>..] = [];
        var pool: u8[>..] = [];
        let doc, issue = json::parse(text, nodes, pool);
        assert(issue.len == 0);
        var reason: u8[>..] = [];
        assert(!toolrecord::fields(doc, text, "env-sources-v1.json", ["schema", "paths"], reason));
        assert(starts_with(reason, "parse tool record failed at env-sources-v1.json: "));
    }
}

fn test_system_browser_is_selected_by_the_runtime_platform_and_receives_one_url_argument() {
    let link = "https://login.example.invalid/authorize?scope=a%20b&state=test";
    assert(signin::browser_argv("darwin", false, "", link)[..] == str("/usr/bin/open\x00", link, "\x00\x00")[..]);
    assert(signin::browser_argv("linux", false, "", link)[..] == str("xdg-open\x00", link, "\x00\x00")[..]);
    assert(signin::browser_argv("windows", false, "", link)[..] ==
        str("rundll32.exe\x00url.dll,FileProtocolHandler\x00", link, "\x00\x00")[..]);
    assert(signin::browser_argv("darwin", true, "disabled", link).len == 0);
}

fn test_plugin_sources_remain_in_the_selected_repository() {
    assert(plugincmd::valid_name("tools-1"));
    assert(!plugincmd::valid_name("../tools"));
    assert(plugincmd::safe_subdir("plugins/content"));
    assert(!plugincmd::safe_subdir("plugins/../other"));
    assert(!plugincmd::safe_subdir("C:\\plugins"));
    assert(!plugincmd::safe_subdir("/external"));
    assert(!plugincmd::safe_leaf(".."));
    assert(plugincmd::repo_key("/tools", "alpha")[..] != plugincmd::repo_key("/tools", "beta")[..]);
    assert(!plugincmd::within("/apps/ab", "/apps/a"));
    assert(plugincmd::within("/apps/a/b", "/apps/a"));
}

fn test_plugin_git_sources_restrict_protocols_refs_and_selectors() {
    var source = plugingit::Source { .. };
    assert(plugingit::parse("org/repo@v1#plugins/one", source));
    assert(source.url[..] == "https://github.com/org/repo.git" && source.reference[..] == "v1");
    assert(source.subdir[..] == "plugins/one");
    assert(plugingit::pinned("0123456789abcdef0123456789abcdef01234567"));
    for input in ["file:///tmp", "-u/tool", "a/b@-x", "a/b@refs/../main", "a/b#../outside", "user/repo@",
                  "git@host:repo#../file", "https://user:pass@example.org/one", "a/b#"] {
        var invalid = plugingit::Source { .. };
        assert(!plugingit::parse(input, invalid));
    }
}

fn test_use_manifest_bounds_include_only_compatible_hosts() {
    for ok in ["0.3", "^0.3.0", "0.3.*", ">=0.3.3, <0.4", "0.3.4", "~0.3.1", "*"] {
        assert(usecatalog::supports("0.3.4", ok));
    }
    for bad in ["0.4", "0.3.5", "<0.3.4", ">0.3.4", "0.*.1", "", ">="] {
        assert(!usecatalog::supports("0.3.4", bad));
    }
}

fn test_provider_listings_preserve_aliases_and_reject_partial_cache_replacement() {
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-versions-", root));
    defer { os::remove_dir_all(root); }
    var index = toolstore::Index { .. };
    var more = false;
    let releases = """[{"version":"v22.3.1","lts":"Jod"},{"version":"v20.8.0","lts":"Iron"},{"version":"v22.1.0","lts":"Jod"}]""";
    assert(toolmeta::parse(index, "core", releases, more) && !more);
    assert(toolmeta::publish(root, "core:node", index));
    var cached = toolstore::Index { .. };
    assert(toolstore::cache(root, "core:node", cached) && cached.found && cached.releases.len == 3);
    assert(cached.aliases.len == 6 && cached.releases[0].id[..] == "20.8.0");
    var selected: u8[>..] = [];
    assert(toolversion::effective(cached.releases, cached.aliases, "lts/*", selected));
    assert(selected[..] == "22" && toolversion::select_version(cached.releases, selected) == 2);
    assert(toolmeta::append(index, "22.1.0", false));
    assert(!toolmeta::publish(root, "core:node", index));
    var after = toolstore::Index { .. };
    assert(toolstore::cache(root, "core:node", after) && after.releases.len == 3);
    var npm = toolstore::Index { .. };
    assert(toolmeta::parse(npm, "npm", """{"versions":{"2.0.0-rc.1":{},"1.9.1":{}},"dist-tags":{"latest":"1.9.1"}}""", more));
    assert(toolstore::sort_listing(npm) && npm.releases[1].prerelease && npm.aliases[0].target[..] == "1.9.1");
    assert(toolmeta::endpoint("npm", "@org/item", 1)[..] == "https://registry.npmjs.org/@org%2fitem");
    var git = toolstore::Index { .. };
    assert(toolmeta::parse(git, "github", """[{"draft":true},{"tag_name":"v1.0","prerelease":false},{"tag_name":"next","prerelease":true}]""", more));
    assert(git.releases.len == 2 && git.releases[0].id[..] == "1.0" && git.releases[1].prerelease);
    assert(!toolmeta::parse(git, "github", """[{"draft":1}]""", more));
    assert(!toolmeta::parse(git, "github", """[{"tag_name":"../bad"}]""", more));
}

fn test_tool_payload_publishes_only_verified_regular_files_and_never_overwrites() {
    var raw: u8[>..] = [];
    assert(tar::add_file(raw, "uv-x64/uv", "binary", 493));
    assert(tar::add_file(raw, "uv-x64/uvx", "companion", 493));
    assert(tar::add_file(raw, "uv-x64/doc/README", "help"));
    tar::finish(raw);
    var gz: u8[>..] = [];
    assert(gzip::compress(raw, 1, gz));
    var pkg = toolpayload::Files { .. };
    assert(toolpayload::archive(pkg, "uv.tar.gz", gz));
    assert(toolpayload::program(pkg, "uv") >= 0);
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-artifact-", root));
    defer { os::remove_dir_all(root); }
    assert(toolpayload::publish(root, "uv", "1.2.3", pkg, false));
    assert(!toolpayload::publish(root, "uv", "1.2.3", pkg, false));
    var row = toolstore::Receipt { .. };
    assert(toolstore::load(row, root, "uv", "1.2.3"));
    let base = toolstore::installation(root, row);
    var data: u8[>..] = [];
    assert(read_file(config::join_path(base, "uvx"), data) && data[..] == "companion");
    data.clear();
    assert(read_file(config::join_path(base, "doc/README"), data) && data[..] == "help");
    var zipfile = zip::Writer { .. };
    assert(zip::writer_add_stored(zipfile, "one/uv.exe", "windows"));
    var zipped: u8[>..] = [];
    zip::writer_finish(zipfile, zipped);
    var win = toolpayload::Files { .. };
    assert(toolpayload::archive(win, "uv.zip", zipped) && toolpayload::program(win, "uv") == 0);
    assert(!toolpayload::add(win, "../other", "bad", true));
    assert(!toolpayload::add(win, "C:/other", "bad", true));
    assert(!toolpayload::archive(win, "invalid.zip", gz));
}

fn test_tool_payload_npm_bin_has_no_package_hooks() {
    var raw: u8[>..] = [];
    assert(tar::add_file(raw, "package/package.json", """{"scripts":{"postinstall":"do-not-invoke"},"bin":{"ntn":"./dist/main.mjs"}}"""));
    assert(tar::add_file(raw, "package/dist/main.mjs", "console.log(42)"));
    tar::finish(raw);
    var gz: u8[>..] = [];
    assert(gzip::compress(raw, 1, gz));
    var pkg = toolpayload::Files { .. };
    assert(!toolpayload::npm(pkg, "missing", gz));
    assert(toolpayload::npm(pkg, "ntn", gz));
    assert(pkg.parts.len == 1 && pkg.parts[0].path[..] == "ntn");
    assert(pkg.data[..] == "#!/usr/bin/env node\nconsole.log(42)");
}

fn test_tool_release_host_assets_need_an_unambiguous_product_and_pinned_origin() {
    let targets = toolrelease::tokens("darwin", "arm64", false);
    let direct = """{"name":"fd-aarch64-apple-darwin.tar.gz","browser_download_url":"https://github.com/sharkdp/fd/releases/download/v1.0.0/fd-aarch64-apple-darwin.tar.gz","digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}""";
    let start = """{"tag_name":"v1.0.0","assets":[{"name":"fd-aarch64-apple-darwin.tar.gz.sha256"},{"name":"fd-aarch64-apple-darwin-baseline.tar.gz"},""";
    let body = str(start, direct, "]}");
    var asset = toolrelease::Asset { .. };
    assert(toolrelease::github(asset, body, "sharkdp/fd", "fd", "1.0.0", targets));
    assert(asset.name[..] == "fd-aarch64-apple-darwin.tar.gz" && asset.integrity.len == 64);
    var stale = toolrelease::Asset { .. };
    assert(!toolrelease::github(stale, body, "sharkdp/fd", "fd", "1.0.1", targets));
    assert(!toolrelease::github(stale, body, "owner/other", "fd", "1.0.0", targets));
    assert(!toolrelease::github(stale, body, "sharkdp/fd", "fd", "1.0.0", toolrelease::tokens("windows", "amd64", false)));
    assert(!toolrelease::github(stale, str(start, direct, ",", direct, "]}"), "sharkdp/fd", "fd", "1.0.0", targets));
    assert(toolrelease::score("dep-darwin-arm64.zip", "aster-office", targets) == -1);
    let musl = toolrelease::tokens("linux", "arm64", true);
    assert(toolrelease::score("fd-aarch64-unknown-linux-gnu.tar.gz", "fd", musl) == -1);
    assert(toolrelease::score("fd-aarch64-unknown-linux-musl.tar.gz", "fd", musl) >= 0);
}

fn test_tool_release_npm_requires_matching_registry_name_version_and_integrity() {
    let body = """{"name":"@scope/ntn","versions":{"1.0.0":{"name":"@scope/ntn","version":"1.0.0","dist":{"tarball":"https://registry.npmjs.org/@scope/ntn/-/ntn-1.0.0.tgz","integrity":"sha512-80ia3A569xQ8/WMf9VHz2J1yH5gNLXpD0QrRv7yGPTgum7RNICLbUJHG1J1C3WkTfSg54NP09B5rblh+kqysfw=="}}}}""";
    var asset = toolrelease::Asset { .. };
    assert(toolrelease::npm(asset, body, "@scope/ntn", "1.0.0"));
    assert(toolrelease::sri(asset.integrity, "Aster") && !toolrelease::sri(asset.integrity, "aster"));
    assert(!toolrelease::sri("abc", "Aster"));
    assert(!toolrelease::npm(asset, body, "ntn", "1.0.0"));
    assert(!toolrelease::npm(asset, body, "@scope/ntn", "2.0.0"));
}

fn test_node_signed_checksums_use_embedded_release_keys() {
    let text = embed_file("../../../crates/use/tool-acquire/src/http/node/testdata/node_v20.11.0_SHASUMS256.txt");
    let sig = embed_file("../../../crates/use/tool-acquire/src/http/node/testdata/node_v20.11.0_SHASUMS256.txt.sig");
    assert(nodesig::verify(text, sig));
    assert(!nodesig::verify(str(text, " extra"), sig));
    assert(!nodesig::verify(text, sig[..sig.len-1]));
    var changed = str(sig);
    changed[changed.len-1] ^= 1;
    assert(!nodesig::verify(text, changed));
    assert(!nodesig::verify(text, "\x89\xff\xff"));
}

fn test_node_archive_requires_both_commands_and_never_links_outside_the_distribution() {
    let sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    assert(nodearchive::stem("20.11.0", "linux", "amd64", "x86_64-unknown-linux-musl").len == 0);
    assert(nodearchive::stem("20.11.0", "windows", "amd64", "")[..] == "node-v20.11.0-win-x64");
    var name: u8[>..] = [];
    assert(nodearchive::checksum(str(sha, "  node.zip\n"), "node.zip", name) && name[..] == sha);
    var twice: u8[>..] = [];
    assert(!nodearchive::checksum(str(sha, "  a\n", sha, "  a\n"), "a", twice));
    var unsafe = toolpayload::Files { .. };
    assert(!nodearchive::append(unsafe, "node", "../bin/npm", "data", true, .File));
    assert(!nodearchive::append(unsafe, "node", "node/bin/npm", "../../outside", false, .Link));
    assert(!nodearchive::append(unsafe, "node", "node/bin/npm", "/outside", false, .Link));
    var z = zip::Writer { .. };
    assert(zip::writer_add_stored(z, "node/node.exe", "node"));
    var win: u8[>..] = [];
    zip::writer_finish(z, win);
    var missing = toolpayload::Files { .. };
    assert(!nodearchive::unpack(missing, "node", win, sha, true));
    var tarball: u8[>..] = [];
    assert(tar::add_dir(tarball, "node/bin"));
    assert(tar::add_dir(tarball, "node/lib"));
    assert(tar::add_file(tarball, "node/bin/node", "node", 493));
    assert(tar::add_file(tarball, "node/bin/npm", "npm", 493));
    assert(tar::add_file(tarball, "node/lib/npx.js", "npx", 493));
    tar::finish(tarball);
    var packed: u8[>..] = [];
    assert(gzip::compress(tarball, 1, packed));
    var pkg = toolpayload::Files { .. };
    assert(nodearchive::unpack(pkg, "node", packed, sha, false));
    assert(pkg.primary[..] == "bin/node");
    assert(nodearchive::append(pkg, "node", "node/bin/npx", "../lib/npx.js", false, .Link));
    var host: u8[>..] = [];
    assert(host_os(host));
    if host[..] == "windows" { return; }
    var root: u8[>..] = [];
    assert(os::create_temp_dir("aster-node-", root));
    defer { os::remove_dir_all(root); }
    assert(toolpayload::publish(root, "node", "20.11.0", pkg, false));
    var row = toolstore::Receipt { .. };
    var disk = toolstore::Layout { .. };
    assert(toolstore::load(row, root, "node", "20.11.0"));
    assert(toolstore::layout(root, row, disk));
    assert(ends_with(disk.program, "/bin/node"));
    var target: u8[>..] = [];
    assert(readlink(config::join_path(toolstore::installation(root, row), "bin/npx"), target));
    assert(target[..] == "../lib/npx.js");
}

fn test_auto_edit_is_local_to_the_paired_pending_editor_request() {
    var client = acpclient::Client { paired: true, aster: true, mode: "acceptEdits", .. };
    for name in ["write", "edit", "patch", "office_file", "bash", "mcp__local__edit"] {
        let raw = str("{\"kind\":\"edit\",\"status\":\"pending\",\"rawInput\":{},\"title\":\"", name, "\"}");
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let doc, issue = json::parse(raw, nodes, strings);
        assert(issue.len == 0);
        client.paired = true;
        assert(acpclient::automatic_edit(client, doc) == (name != "bash" && name != "mcp__local__edit"));
        client.paired = false;
        assert(!acpclient::automatic_edit(client, doc));
    }
    assert(acpclient::wire_mode("acceptEdits") == "default" && acpclient::wire_mode("dontAsk") == "default");
    assert(acpclient::wire_mode("plan") == "plan");
}
