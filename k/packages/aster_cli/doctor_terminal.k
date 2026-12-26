namespace terminal_probe;
import std;
import os;
import aster_core.config_paths;

struct Facts {
    name: u8[..32] = "unknown",
    label: u8[..32] = "Unknown",
    mux: u8[..32] = "undetected",
    mux_label: u8[..32] = "None detected",
    byobu: bool = false,
    tmux: bool = false,
    ssh: bool = false,
    no_color: bool = false,
    newline: u8[..32] = "",
    vte: u8[..12] = "",
    display: u8[..16] = "unknown",
    container: bool = false,
    native: u8[..32] = "unavailable",
    tool: u8[..16] = "arboard",
    osc: bool = false,
    capability: u8[..16] = "unsupported",
    wrap: bool = false,
    delivery: u8[..16] = "failed",
}

fn get(key: const u8[:]) -> u8[>..] {
    var s: u8[>..] = [];
    env(key, s);
    return s;
}

fn present(key: const u8[:]) -> bool {
    var s: u8[>..] = [];
    return env(key, s);
}

fn marked(key: const u8[:]) -> bool { return get(key).len > 0; }

fn identify() -> const u8[:] {
    if marked("CURSOR_TRACE_ID") { return "cursor"; }
    var askpass = get("VSCODE_GIT_ASKPASS_MAIN");
    if askpass.len > 0 {
        to_lower(askpass);
        if find(askpass, "cursor") >= 0 { return "cursor"; }
        if find(askpass, "windsurf") >= 0 { return "windsurf"; }
        return "vs_code";
    }
    let program = get("TERM_PROGRAM");
    var key: u8[>..] = [];
    for c in trim(program[..]) { if !contains(" -_.", c) { key.push(c); } }
    to_lower(key);
    if key[..] == "appleterminal" { return "apple_terminal"; }
    if key[..] == "iterm" || key[..] == "iterm2" || key[..] == "itermapp" { return "iterm2"; }
    if key[..] == "warp" || key[..] == "warpterminal" { return "warp"; }
    if key[..] == "vscode" { return "vs_code"; }
    if key[..] == "grokdesktop" { return "grok_desktop"; }
    if key[..] == "windowsterminal" { return "windows_terminal"; }
    for name in ["ghostty", "wezterm", "kitty", "alacritty", "rio", "terminator", "zed", "otty"] {
        if key[..] == name { return name; }
    }
    var emulator = get("TERMINAL_EMULATOR");
    to_lower(emulator);
    if find(emulator, "jetbrains") >= 0 || find(emulator, "jediterm") >= 0 { return "jetbrains"; }
    if marked("WEZTERM_VERSION") { return "wezterm"; }
    var lc = get("LC_TERMINAL");
    to_lower(lc);
    if marked("ITERM_SESSION_ID") || marked("ITERM_PROFILE") || lc[..] == "iterm2" { return "iterm2"; }
    if marked("TERM_SESSION_ID") { return "apple_terminal"; }
    let term = get("TERM");
    if marked("KITTY_WINDOW_ID") || find(term, "kitty") >= 0 { return "kitty"; }
    if marked("ALACRITTY_SOCKET") || term[..] == "alacritty" { return "alacritty"; }
    if term[..] == "rio" { return "rio"; }
    if term[..] == "foot" || term[..] == "foot-extra" || term[..] == "foot-direct" { return "foot"; }
    if marked("TERMINATOR_UUID") { return "terminator"; }
    if marked("VTE_VERSION") { return "vte"; }
    if marked("WT_SESSION") { return "windows_terminal"; }
    return "unknown";
}

fn label(name: const u8[:]) -> const u8[:] {
    let names = ["apple_terminal", "iterm2", "warp", "vs_code", "cursor", "windsurf", "ghostty", "wezterm", "kitty",
        "alacritty", "rio", "terminator", "zed", "otty", "windows_terminal", "grok_desktop", "jetbrains", "vte", "foot"];
    let labels = ["Apple Terminal", "iTerm2", "Warp", "VS Code", "Cursor", "Windsurf", "Ghostty", "WezTerm", "Kitty",
        "Alacritty", "Rio", "Terminator", "Zed", "Otty", "Windows Terminal", "Aster Code Desktop", "JetBrains", "VTE", "foot"];
    for item, i in names { if item == name { return labels[i]; } }
    return "Unknown";
}

fn multiplexer(f: Facts&) {
    var backend = get("BYOBU_BACKEND");
    to_lower(backend);
    let byobu = backend.len > 0 || marked("BYOBU_CONFIG_DIR") || marked("BYOBU_DISTRO");
    if backend[..] == "tmux" || (backend[..] != "screen" && marked("TMUX")) {
        f.mux = "tmux"; f.mux_label = "tmux"; f.byobu = byobu; f.tmux = true;
    } else if backend[..] == "screen" || (byobu && marked("STY")) {
        f.mux = "screen"; f.mux_label = "GNU screen"; f.byobu = true;
    } else if marked("ZELLIJ") || marked("ZELLIJ_SESSION_NAME") {
        f.mux = "zellij"; f.mux_label = "Zellij";
    } else if marked("STY") {
        f.mux = "screen"; f.mux_label = "GNU screen";
    } else if marked("HERDR_ENV") {
        f.mux = "herdr"; f.mux_label = "herdr";
    } else if marked("CMUX_SOCKET_PATH") || marked("CMUX_PANEL_ID") || marked("CMUX_BUNDLE_ID") {
        f.mux = "cmux"; f.mux_label = "cmux";
    }
}

fn installed(name: const u8[:]) -> bool {
    let paths = get("PATH");
    for folder in split(paths, ':') {
        if folder.len > 0 && file_exists(config::join_path(folder, name)) { return true; }
    }
    return false;
}

fn clipboard(f: Facts&, host: const u8[:]) {
    f.wrap = present("GROK_OSC52_SINK") || present("LC_GROK_OSC52_SINK");
    if host == "darwin" { f.display = "quartz"; f.tool = "pbcopy"; }
    else if host == "windows" { f.display = "win32"; }
    else if host == "linux" {
        if marked("WAYLAND_DISPLAY") {
            f.display = "wayland";
            if installed("wl-copy") { f.tool = "wl-copy"; }
        } else if marked("DISPLAY") {
            f.display = "x11";
            if installed("xclip") { f.tool = "xclip"; }
            else if installed("xsel") { f.tool = "xsel"; }
        } else {
            f.container = file_exists("/.dockerenv") || file_exists("/run/.containerenv") || marked("container");
        }
    }
    let remote = f.ssh || f.container;
    if remote { f.native = "remote_only"; }
    else if f.display[..] != "unknown" && (f.display[..] != "wayland" || f.tool[..] == "wl-copy") {
        f.native = "local_available";
    }
    f.osc = !present("GROK_CLIPBOARD_NO_OSC52") && (host == "linux" || remote || f.tmux || f.wrap);
    if f.name[..] == "unknown" { f.capability = "unknown"; }
    if f.wrap { f.capability = "supported"; }
    for name in ["ghostty","kitty","wezterm","alacritty","foot","rio","windows_terminal","iterm2","vs_code","cursor","windsurf","zed"] {
        if name == f.name[..] { f.capability = "supported"; }
    }
    if f.native[..] == "local_available" || f.tmux || (f.osc && f.capability[..] == "supported") { f.delivery = "confirmed"; }
    else if f.osc && remote && f.capability[..] == "unknown" { f.delivery = "unverified"; }
}

fn collect() -> Facts {
    var f = Facts { .. };
    var host: u8[>..] = [];
    host_os(host);
    var brand = identify();
    if brand == "unknown" && host[..] == "windows" { brand = "windows_terminal"; }
    f.name.clear(); f.name.append(brand);
    f.label.clear(); f.label.append(label(brand));
    f.ssh = marked("SSH_CONNECTION") || marked("SSH_TTY") || marked("SSH_CLIENT");
    f.no_color = present("NO_COLOR");
    multiplexer(f);
    clipboard(f, host);
    if brand == "vs_code" || brand == "cursor" || brand == "windsurf" || brand == "zed" {
        f.newline = "xterm_js";
    } else if brand == "vte" || brand == "terminator" {
        let raw = get("VTE_VERSION");
        let version, valid = parse_uint(raw);
        if valid && version < 8200 && raw.len <= 12 { f.vte.append(raw[..]); f.newline = "vte"; }
        else if !valid { f.newline = "no_kitty_keyboard_protocol"; }
    } else if brand == "otty" || (brand == "unknown" && f.mux[..] == "undetected") {
        f.newline = "no_kitty_keyboard_protocol";
    }
    return f;
}
