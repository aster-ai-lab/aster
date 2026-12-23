// Both binaries stamp the same source bytes, including uncommitted Rust changes.
use std::io::{self, Write};
use std::path::{Component, Path};
use std::process::Command;

pub fn stamp(root: &Path) -> io::Result<()> {
    println!("cargo:rerun-if-env-changed=ASTER_CLI_PAIR_SOURCES");
    let listed = match std::env::var_os("ASTER_CLI_PAIR_SOURCES") {
        Some(path) => {
            println!("cargo:rerun-if-changed={}", Path::new(&path).display());
            std::fs::read(path)?
        }
        None => {
            let listed = Command::new("git")
                .current_dir(root)
                .args([
                    "ls-files",
                    "-z",
                    "--cached",
                    "--others",
                    "--exclude-standard",
                    "--",
                    "apps/aster",
                    "crates",
                    "Cargo.toml",
                    "Cargo.lock",
                    "rust-toolchain.toml",
                    ".cargo/config.toml",
                    "scripts/cli_pair_build.rs",
                ])
                .output()?;
            if !listed.status.success() {
                return Err(io::Error::other("cannot enumerate CLI pair sources"));
            }
            listed.stdout
        }
    };
    let mut paths = listed
        .split(|byte| *byte == 0)
        .filter(|path| !path.is_empty())
        .map(|path| {
            let path = String::from_utf8(path.to_vec()).map_err(io::Error::other)?;
            if Path::new(&path)
                .components()
                .any(|component| !matches!(component, Component::Normal(_)))
            {
                return Err(io::Error::other("invalid CLI pair source path"));
            }
            Ok(path)
        })
        .collect::<io::Result<Vec<_>>>()?;
    paths.sort();
    paths.dedup();
    if paths.is_empty() {
        return Err(io::Error::other("empty CLI pair source list"));
    }
    let input_path =
        std::env::temp_dir().join(format!("aster-cli-pair-{}.bin", std::process::id()));
    let mut input = std::fs::File::create(&input_path)?;
    let output = (|| {
        for path in paths {
            let file = root.join(&path);
            let Ok(metadata) = file.symlink_metadata() else {
                continue;
            };
            if !metadata.is_file() && !metadata.file_type().is_symlink() {
                continue;
            }
            println!("cargo:rerun-if-changed={}", file.display());
            let bytes = if metadata.file_type().is_symlink() {
                std::fs::read_link(&file)?
                    .to_string_lossy()
                    .as_bytes()
                    .to_vec()
            } else {
                std::fs::read(&file)?
            };
            input.write_all(path.as_bytes())?;
            input.write_all(&[0])?;
            input.write_all(&(bytes.len() as u64).to_le_bytes())?;
            input.write_all(&bytes)?;
        }
        drop(input);
        // A file avoids stalling the build script on the large streaming stdin pipe.
        Command::new("git")
            .current_dir(root)
            .arg("hash-object")
            .arg(&input_path)
            .output()
    })();
    let _ = std::fs::remove_file(&input_path);
    let output = output?;
    if !output.status.success() {
        return Err(io::Error::other("cannot hash CLI pair sources"));
    }
    let digest = String::from_utf8(output.stdout).map_err(io::Error::other)?;
    let target = std::env::var("TARGET").map_err(io::Error::other)?;
    println!(
        "cargo:rustc-env=ASTER_PAIR_BUILD_ID=aster-cli-pair-v1:{}:{target}",
        digest.trim()
    );
    Ok(())
}
