"""Build the pinned AsterDive companion with localized HUD labels before packaging."""

import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.request import urlopen

VERSION = "0.3.0"
URL = f"https://codeload.github.com/lymvista/DeskDive/tar.gz/refs/tags/v{VERSION}"
DIGEST = "1e87622a6bc90d403b4b21e727641f3e5f6584c814cdca63e1fe7f58d75ed2c5"
LIMIT = 16 * 1024 * 1024
BINARIES = {"macos": "asterdive", "windows": "asterdive.exe", "linux": "asterdive"}


def replace_once(path, old, new):
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise ValueError(f"Unexpected AsterDive source in {path.name}")
    path.write_bytes(text.replace(old, new).encode("utf-8"))


def prepare_capture(src):
    # Filtering a full display mixes background pixels into the window's edges.
    # Compare the original foreground pixels before resizing the model image.
    replace_once(src / "desktop/mod.rs",
                 "    pub active_window: Option<WindowInfo>,",
                 "    pub active_window: Option<WindowInfo>,\n    pub window_pixels: Option<u128>,")
    replace_once(src / "bench/cuda.rs", "        active_window: None,",
                 "        active_window: None,\n        window_pixels: None,")
    replace_once(src / "desktop/driver.rs",
                 "    let frame = if frame.width() > w || frame.height() > h {",
                 """    let window_pixels = active_window.as_ref().and_then(|window| {
        let rect = window.bounds?;
        let x: u32 = rect.x.checked_sub(bounds.x)?.try_into().ok()?;
        let y: u32 = rect.y.checked_sub(bounds.y)?.try_into().ok()?;
        let end = x.checked_add(rect.width)?;
        let bottom = y.checked_add(rect.height)?;
        if x >= end || y >= bottom || end > bounds.width || bottom > bounds.height {
            return None;
        }
        let mut hash = xxhash_rust::xxh3::Xxh3::new();
        for row in frame.as_raw().chunks_exact(bounds.width as usize * 4)
            .skip(y as usize).take(rect.height as usize)
        {
            hash.update(&row[x as usize * 4..end as usize * 4]);
        }
        Some(hash.digest128())
    });
    let frame = if frame.width() > w || frame.height() > h {""")
    shutil.copyfile(Path(__file__).with_name("desktop_thumbnail.rs"), src / "desktop/thumbnail.rs")
    replace_once(src / "desktop/mod.rs", "mod driver;", "mod driver;\nmod thumbnail;")
    # Average source blocks only when both axes shrink at least twofold.
    # Preserve triangle filtering for small text at near-native scale.
    replace_once(src / "desktop/driver.rs",
                 """        image::imageops::resize(
            &frame,
            scaled(frame.width()),
            scaled(frame.height()),
            image::imageops::FilterType::Triangle,
        )""",
                 """        let width = scaled(frame.width());
        let height = scaled(frame.height());
        if width <= frame.width() / 2 && height <= frame.height() / 2 {
            super::thumbnail::thumbnail(&frame, width, height)
        } else {
            image::imageops::resize(&frame, width, height, image::imageops::FilterType::Triangle)
        }""")
    replace_once(src / "desktop/driver.rs", "        observation_id: core.sequence.",
                 "        window_pixels,\n        observation_id: core.sequence.")
    replace_once(src / "mcp.rs", '        "active_window": observation.active_window,',
                 '''        "active_window": observation.active_window,
        "window_pixels": observation.window_pixels.map(|v| format!("{v:032x}")),''')
    # Pre-dispatch checks need a fresh envelope and the original window hash,
    # but no model image. Keep the same capture and verification pipeline.
    mcp = src / "mcp.rs"
    replace_once(mcp, '"properties":{"monitor_id":',
                 '"properties":{"metadata_only":{"type":"boolean"},"monitor_id":')
    replace_once(mcp, "            let capture = capture_params(args)?;",
                 """            let mut args = args;
            let metadata_only = match args.as_object_mut().and_then(|obj| obj.remove("metadata_only")) {
                None => false,
                Some(Value::Bool(value)) => value,
                _ => return Err(error(-32602, "Expected boolean metadata_only")),
            };
            let capture = capture_params(args)?;""")
    replace_once(mcp, "screenshot(envelope(&status), observation).await",
                 "screenshot(envelope(&status), observation, metadata_only).await")
    replace_once(mcp, "fn screenshot(mut header: Envelope, observation: Observation)",
                 "fn screenshot(mut header: Envelope, observation: Observation, metadata_only: bool)")
    encode = """    let data = tokio::task::spawn_blocking(move || {
        let mut png = Vec::new();
        PngEncoder::new(&mut png).write_image(&frame, width, height, ExtendedColorType::Rgba8)?;
        Ok::<_, image::ImageError>(STANDARD.encode(png))
    })
    .await
    .map_err(|_| error(-32603, "Image encoder unavailable"))?
    .map_err(|err| error(-32603, err.to_string()))?;"""
    replace_once(mcp, encode, "")
    replace_once(mcp, '        "pointer": observation.pointer,',
                 '        "supports_recheck": true,\n        "pointer": observation.pointer,')
    replace_once(mcp, '        "height": height,\n    });',
                 """        "height": height,
    });
    if metadata_only {
        return Ok(json!({"content":[{"type":"text","text":meta.to_string()}],"isError":false}));
    }
""" + encode)
    # Resolve the primary before reading any pixels, including internal verification frames.
    replace_once(src / "desktop/driver.rs",
                 "    let bounds = CoordinateMapper::new(monitors.clone())?.bounds(request.monitor_id.as_deref())?;",
                 """    let mapper = CoordinateMapper::new(monitors.clone())?;
    let mut primary = monitors.iter().filter(|m| m.primary);
    let display = primary.next().ok_or_else(|| DesktopError::Backend("missing primary".into()))?;
    if primary.next().is_some() || request.monitor_id.as_ref().is_some_and(|id| id != &display.id) {
        return Err(DesktopError::InvalidInput("expected unique primary display".into()));
    }
    let bounds = mapper.bounds(Some(&display.id))?;""")
    # XSync acknowledges the unmap, but clients still need time to handle Expose.
    replace_once(src / "overlay/x11.rs",
                 """            if self.composited()? {
                // The manager repaints asynchronously after UnmapNotify.
                std::thread::sleep(Duration::from_millis(34));
                c.sync()?;
            }""",
                 """            std::thread::sleep(Duration::from_millis(34));
            c.sync()?;""")
    # AppKit normally excludes the HUD from capture. Only the orderOut fallback
    # needs a compositor interval on the native overlay worker. Windows uses DwmFlush.
    replace_once(src / "overlay/native.rs",
                 """                if hide {
                    self.hide()?;
                }""",
                 """                if hide {
                    self.hide()?;
                    #[cfg(target_os = "macos")]
                    std::thread::sleep(Duration::from_millis(34));
                }""")


def localize(src):
    # Only touch the overlay. MCP messages and user-provided text retain their wire values.
    labels = json.loads(Path(__file__).with_name("asterdive_hud.json").read_text(encoding="utf-8"))
    locales = labels.pop("locales")
    files = {src / "overlay" / name: (src / "overlay" / name).read_text(encoding="utf-8")
             for name in ("layout.rs", "render.rs")}
    arms = []
    for key, values in labels.items():
        if len(values) != len(locales) or not all(values):
            raise ValueError(f"Incomplete HUD translation for {key}")
        if not any(key in text for text in files.values()):
            raise ValueError(f"Missing upstream HUD key {key}")
        for path, text in files.items():
            files[path] = text.replace(key, f"aster_label({key})")
        arms.append(f"        {key} => {json.dumps(values, ensure_ascii=False)}[*LANG],")
    for path, text in files.items():
        path.write_bytes(text.encode("utf-8"))
    source = """
pub fn aster_label(key: &'static str) -> &'static str {
    static LANG: std::sync::LazyLock<usize> = std::sync::LazyLock::new(|| {
        let locale = std::env::var("ASTERDIVE_LOCALE").unwrap_or_default();
        LOCALES.iter().position(|s| *s == locale).unwrap_or(0)
    });
    match key {
ARMS
        _ => key,
    }
}
""".replace("LOCALES", json.dumps(locales)).replace("ARMS", "\n".join(arms))
    with (src / "ui_copy.rs").open("ab") as out:
        out.write(source.encode("utf-8"))


def unpack(data, root):
    prefix = f"DeskDive-{VERSION}"
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive:
            path = PurePosixPath(member.name)
            if (not path.parts or path.parts[0] != prefix or ".." in path.parts
                    or "\\" in member.name or ":" in member.name
                    or not (member.isfile() or member.isdir())):
                raise ValueError("Unexpected AsterDive source archive member")
            if member.isfile():
                target = root.joinpath(*path.parts[1:])
                target.parent.mkdir(exist_ok=True, parents=True)
                with archive.extractfile(member) as source, target.open("xb") as out:
                    shutil.copyfileobj(source, out)


def isolate_workspace(root):
    """Treat the extracted companion as a standalone Cargo workspace."""
    manifest = root / "Cargo.toml"
    if "[workspace]" not in manifest.read_text(encoding="utf-8").splitlines():
        with manifest.open("a", encoding="utf-8") as out:
            out.write("\n[workspace]\n")


def stage(platform, destination, target_triple=None, runner=None):
    binary = BINARIES[platform]
    destination = destination.resolve()
    destination.mkdir(parents=True, exist_ok=True)
    cached = destination / f"asterdive-{VERSION}.tar.gz"
    with (cached.open("rb") if cached.exists() else urlopen(URL, timeout=180)) as source:
        data = source.read(LIMIT + 1)
    if len(data) > LIMIT or hashlib.sha256(data).hexdigest() != DIGEST:
        raise ValueError("AsterDive source checksum mismatch")
    if not cached.exists():
        cached.write_bytes(data)
    target = destination / "build"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        unpack(data, root)
        isolate_workspace(root)
        prepare_capture(root / "src")
        localize(root / "src")
        cmd = ["cargo"]
        if runner:
            cmd.append(runner)
        if runner != "zigbuild":
            cmd.append("build")
        cmd.extend(["--locked", "--release", "--bin", "deskdive"])
        if target_triple:
            triple = f"{target_triple}.2.31" if platform == "linux" and runner == "zigbuild" else target_triple
            cmd.extend(["--target", triple])
        cmd.extend(["--manifest-path", str(root / "Cargo.toml"), "--target-dir", str(target)])
        subprocess.run(cmd, check=True)
        release_dir = (target / target_triple / "release") if target_triple else (target / "release")
        built = release_dir / binary.replace("asterdive", "deskdive")
        with tempfile.TemporaryDirectory(dir=destination) as staging:
            staged = Path(staging) / binary
            shutil.copyfile(built, staged)
            staged.chmod(0o755)
            staged.replace(destination / binary)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("platform", choices=tuple(BINARIES))
    parser.add_argument("destination", type=Path)
    parser.add_argument("--target", dest="target_triple", default=None)
    parser.add_argument("--runner", default=None)
    args = parser.parse_args()
    stage(args.platform, args.destination, target_triple=args.target_triple, runner=args.runner)
