namespace tracecmd;
import std;
import os;
import time;
import path;
import json;
import toml;
import archive.tar;
import compress.gzip;
import aster_json;
import aster_core.config_paths;
import aster_core.store_files;
import .command_args;
import .command_output;
import .trace_upload;
import .plugin_config;
import .trace_archive;
import .usage_command;

fn separate_output(directory: const u8[:], parent: const u8[:]) -> bool {
    var root: u8[>..] = [];
    var destination: u8[>..] = [];
    if !realpath(directory, root) || !realpath(if parent.len == 0 { "." } else { parent }, destination) { return false; }
    return destination[..] != root[..] && !(destination.len > root.len && starts_with(destination, root) &&
        path::is_sep(destination[root.len]));
}

fn run(start: i32, version: const u8[:]) -> i32 {
    var args = cmdargs::Args { .. };
    let result = cmdargs::parse(args, "trace", start);
    if result >= 0 { return result; }
    let id = cmdargs::get(args, "session_id");
    let machine = cmdargs::has(args, "json");
    let local = cmdargs::has(args, "local");
    if !store::valid_id(id) || id[0] == '.' { return cmdout::fail("Invalid session ID"); }
    let home = store::product_home();
    let directory = usagecommand::locate(id, false);
    if directory.len == 0 {
        return cmdout::fail(str("Session '", id, "' not found under ", cmdout::home_label(home), "/sessions"));
    }
    if !machine { write_stderr(str("Found session at: ", directory[..], "\n")); }
    var doc = toml::Doc { .. };
    var raw: u8[>..] = [];
    let file = config::join_path(home, "config.toml");
    if stat_kind(file, false) != 0 &&
        (!store::read_bounded(file, pluginprefs::LIMIT, raw) || pluginprefs::parse(raw, doc) < 0) {
        return cmdout::fail("Failed to create agent config: invalid user configuration");
    }
    let enabled, cfg = snapshot(doc);
    if !machine { write_stderr("Building session trace archive...\n"); }
    var archive: u8[>..] = [];
    let status = bundle(archive, home, directory, id, version, cfg);
    if status != 0 { return status; }
    var fallback: u8[>..] = [];
    var failed = false;
    if !local {
        if !enabled { fallback.append("trace_upload_disabled"); }
        else {
            var url: u8[>..] = [];
            failed = !traceupload::send(id, archive, doc, url, fallback);
            if url.len > 0 {
                if machine {
                    return cmdout::write(str("{\"session_id\":", value::quoted(id)[..],
                        ",\"status\":\"uploaded\",\"url\":", value::quoted(url)[..], "}\n"));
                }
                return cmdout::write(str(url[..], "\n"));
            }
        }
        if !machine { write_stderr(str("Trace upload: ", fallback[..], ". Exporting locally.\n")); }
    }
    let folder = config::join_path(home, "trace-exports");
    let default_path = config::join_path(folder, str(id, ".tar.gz"));
    let output = cmdargs::get(args, "output", default_path);
    let parent = path::dir(output);
    if parent.len > 0 && !is_dir(parent) && !os::make_dir_all(parent) {
        if stat_kind(parent, false) == 1 { return cmdout::fail(str("Failed to create ", parent, ": File exists (os error 17)")); }
        return cmdout::fail(str("Failed to create ", parent));
    }
    if !separate_output(directory, parent) { return cmdout::fail("Trace output must be outside the session directory"); }
    if (parent.len > 0 && stat_kind(parent, false) != 2) || !store::write_private(output, archive) { return cmdout::fail(str("Failed to write ", output)); }
    if machine {
        var out = str("{\"session_id\":", value::quoted(id)[..], ",\"status\":\"", if failed { "failed" } else { "exported" },
            "\",\"local_path\":", value::quoted(output)[..]);
        if failed { format(out, ",\"error\":", value::quoted(fallback)[..]); }
        else if fallback.len > 0 { format(out, ",\"fallback_reason\":", value::quoted(fallback)[..]); }
        out.append("}\n");
        let code = cmdout::write(out);
        return if failed { 1 } else { code };
    }
    write_stderr(str("Session trace exported (", archive.len / 1024, " KB):\n  ", output, "\n"));
    let code = cmdout::write(str(output, "\n"));
    return if failed { 1 } else { code };
}

fn boolean(name: const u8[:], fallback: bool) -> bool {
    var text: u8[>..] = [];
    if !env(name, text) { return fallback; }
    if text[..] == "1" || text[..] == "true" || text[..] == "yes" || text[..] == "on" { return true; }
    if text[..] == "0" || text[..] == "false" || text[..] == "no" || text[..] == "off" { return false; }
    return fallback;
}

fn snapshot(doc: toml::Doc&) -> bool, u8[>..] {
    let mode, _ = toml::get_bool(doc, "features.telemetry");
    let configured, supplied = toml::get_bool(doc, "telemetry.trace_upload");
    let default_enabled = boolean("GROK_TELEMETRY_ENABLED", mode);
    let enabled = !boolean("DISABLE_TELEMETRY", false) &&
        boolean("GROK_TELEMETRY_TRACE_UPLOAD", if supplied { configured } else { default_enabled });
    var bucket: u8[>..] = [];
    let configured_bucket = toml::get_str(doc, "endpoints.trace_upload_bucket", bucket);
    var setting: u8[>..] = [];
    let source = if env("GROK_TELEMETRY_GCS_BUCKET", setting) && setting.len > 0 { "env" }
        else if configured_bucket { "config" } else { "unconfigured" };
    let direct = starts_with(trim(bucket), "s3://") || starts_with(trim(bucket), "gs://");
    var out = str("{\n  \"trace_upload_enabled\": ", enabled, ",\n  \"telemetry_trace_upload\": ");
    if supplied { json::format_bool(out, configured); } else { out.append("null"); }
    format(out, ",\n  \"custom_upload_url\": ", toml::has(doc, "endpoints.trace_upload_url"),
        ",\n  \"bucket_url_source\": \"", source, "\",\n  \"direct_upload_configured\": ", direct,
        ",\n  \"has_bucket_configured\": ", configured_bucket,
        ",\n  \"has_region_configured\": ", toml::has(doc, "endpoints.trace_upload_region"),
        ",\n  \"has_custom_endpoint\": ", toml::has(doc, "endpoints.trace_upload_endpoint_url"),
        ",\n  \"has_credentials_file\": ", toml::has(doc, "endpoints.trace_upload_credentials_file"),
        ",\n  \"has_inline_credentials\": ", toml::has(doc, "endpoints.trace_upload_credentials"),
        ",\n  \"has_deployment_key\": ", toml::has(doc, "endpoints.deployment_key"), "\n}");
    return enabled, out;
}

fn bundle(archive: u8[>..]&, home: const u8[:], directory: const u8[:], id: const u8[:],
          version: const u8[:], cfg: const u8[:]) -> i32 {
    var data: u8[>..] = [];
    let code = tracearchive::directory(data, directory, id);
    if code != 0 { return code; }
    let count = tracearchive::memory(data, home, id);
    var host: u8[>..] = [];
    var arch: u8[>..] = [];
    var stamp: u8[>..] = [];
    let now = time::wall_ns();
    if !host_os(host) || !host_arch(arch) || !time::format_rfc3339(now / 1000000000, stamp) {
        return cmdout::fail("Failed to determine trace metadata");
    }
    let fraction = str(1000000000 + now % 1000000000);
    let digits = if now % 1000000 == 0 { 3 } else if now % 1000 == 0 { 6 } else { 9 };
    stamp.resize(stamp.len - 1, 0);
    if now % 1000000000 != 0 { format(stamp, ".", fraction[1..1+digits]); }
    stamp.append("+00:00");
    let name = if host[..] == "darwin" { "macos" } else { host[..] };
    let cpu = if arch[..] == "arm64" { "aarch64" } else if arch[..] == "amd64" { "x86_64" } else { arch[..] };
    let meta = str("{\n  \"session_id\": ", value::quoted(id)[..], ",\n  \"grok_version\": ", value::quoted(version)[..],
        ",\n  \"os\": \"", name, "\",\n  \"arch\": \"", cpu, "\",\n  \"exported_at\": \"", stamp[..],
        "\",\n  \"memtrace_files\": ", count, "\n}");
    if count < 0 || !tracearchive::add(data, str(id, "/trace_config.json"), cfg) ||
        !tracearchive::add(data, str(id, "/export_metadata.json"), meta) {
        return cmdout::fail("Session trace archive too large");
    }
    tar::finish(data);
    if !gzip::compress(data, 6, archive) { return cmdout::fail("Failed to finalize tar.gz archive"); }
    return 0;
}
