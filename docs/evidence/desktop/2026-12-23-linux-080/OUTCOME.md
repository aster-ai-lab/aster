# Desktop v0.8.0 Linux installer verification

The local Apple Silicon macOS 27.2 host runs kact 0.6.0, Cargo 1.97.1 for
the parent and stable Cargo 1.99.1 for both clients. The Linux target is
Debian 12 with WebKitGTK 4.1, on arm64 and amd64. Linux desktop binaries
use glibc 2.36 and the companion binaries retain the 2.31 baseline.

## Inputs and commands

The build requires a fresh native `target/release/aster-acp` as its
BUILD_ID reference, Cargo Zigbuild, Zig, pkg-config, Docker with both Linux
platforms and both Linux GNU Rust targets in the pinned and client toolchains.
It uses the parent release ACP and separate product-specific
AsterDive engines. Each renderer must already be built in its client's
`apps/web/dist`. The Aster renderer uses the current Office build.

From the parent checkout, run the following for each architecture and stage.

```sh
for arch in arm64 x64; do
  for stage in sysroot acp engines hosts work debs; do
    kact workflow_dispatch -W .kact/desktop-linux.yml -j "linux-$stage" \
      -P self-hosted=-self-hosted --action-offline-mode \
      --env PATH="$PATH" --env CARGO_BUILD_JOBS=2 --env DESKTOP_ARCH="$arch"
  done
done
```

The `libraries` job revalidates cached downloads and resumes extraction using
existing Debian metadata. On this host the initial sequential ARM download
was interrupted for slow transfers. The resumed run used Debian's signed
package metadata and checked SHA-256 after parallel downloads with
`--env DEBIAN_MIRROR=https://mirrors.aliyun.com`. The original extraction
shell reported a variable error after extraction while its script was being
updated. Rerunning `libraries` passed on both architectures, including
pkg-config checks for GTK, WebKit, the system tray and OpenSSL. The downloads
covered 520 ARM64 and 522 x64 Debian packages. Independent cross-link
probes calling WebKitGTK and GTK version APIs ran successfully under
`debian:bookworm-slim` on both Docker platforms. A Zig preprocessing
probe initially failed to locate Debian's architecture-specific OpenSSL
configuration. Exposing those two headers in each temporary sysroot
fixed the probe for both architectures. The first ARM64 host link could
not find libz because Debian shipped a symlink to an absolute path.
Resolving that symlink within each sysroot fixed the cross-link.

The four AsterDive binaries each reported `deskdive 0.3.0` in the corresponding
Debian container, with resolved library dependencies. Each binary contained
its own product's HUD labels and no labels for the other client.

## Brand separation

The initial shared Cargo target directory reused Aster's same-version
`aster-agent-acp` in ToWork. The ARM64 executable had the ToWork bundle
identifier but lacked its system role. Splitting the Cargo directories
and recompiling the local workspace crates restored the role. The Debian
job checks the role in the extracted main executable and rejects the
other client's bundle identifier. The two engine architectures ran
sequentially and now also have separate staging paths.

A local byte comparison checked every renderer URL and stored payload
against both host architectures, covering 268 Aster files and 322 ToWork
files per architecture. Compressed ToWork snapshots also decompressed to the original
renderer bytes. `scripts/check_desktop_office.py` verified all 20 required
Aster Office resources.

The first x64 package verification stopped at the Aster bundle identifier.
LLVM encoded the 15 bytes as two 8-byte stores at offsets 7 and 0.
The fallback matches the exact x64 instruction sequence that writes
`r.client` and `ai.aster` at those offsets. It applies to Aster x64 only.
Other code generation patterns fail verification until reviewed.

## ToWork configuration

Before the change, both the first-run configuration seeding function and
its caller were excluded from Linux builds. The corresponding tests also
lacked Linux paths. The client now copies the local preset only if the user's
own ACL is absent. The tests use the platform-specific host fixture.

From `apps/work`, `cargo fmt --all -- --check` passed and
`cargo test --locked -p aster-core --features claude,codex,acp,antigravity-store --lib registry::bundled_tests`
passed 7 tests on the Mac. Compiler checks of the two conditional attributes
confirmed activation on ARM64 and x64 Linux, ARM64 macOS and x64 Windows.
`cargo clippy --locked -p aster-core --all-targets --no-deps --features claude,codex,acp,antigravity-store -- -D warnings`
passed on macOS.

## Installer verification

Both `linux-debs` jobs passed. The first ARM64 engine and ACP runs
completed compilation but encountered shell errors as the running scripts
were edited. The corresponding kact reruns passed before packaging.
The two architectures used separate target triples. The isolated ToWork
directories reused third-party dependency caches after cleaning all
workspace crates in the copies.

Each of the four Debian packages was extracted with `dpkg-deb -x` in a
network-disabled Debian container. The checks covered package metadata,
launcher, icon, Tauri DEB marker, host identity and executable permissions.
All 12 extracted ELF files matched the target architecture and passed
`ldd` against the respective Debian libraries. All four ACP processes
reported the same source ID `3ba5dc2f65c7b7779ba5a2021d56e5518e036e3d`
and the expected Linux target via `--build-id`. Both ToWork ACP processes
loaded their packaged preset using `--desktop-catalog --configured-models-only
--list-provider-settings`. All four AsterDive processes passed `--version`.

Running `shasum -a 256 -c *.deb.sha256` inside each output directory passed
for all four packages.

```text
bea3b28b07d47f41c34ddaf2f7afb4bb7780f0acb2f3ce6f1e4353e8db67ef67  Aster-0.8.0-linux-arm64.deb
9501f9c6df15fd5b414e47f821fb67e8eeeba6b7ffc147b95d6779a9c0695b39  ToWork-0.8.0-linux-arm64.deb
97665fd222893827bad3dad14a1282116ad4dacda3cbd99a2599f4f09894adca  Aster-0.8.0-linux-x64.deb
995878ca2621d6c96878a904878410f35913ee908186814eb8263c3882212700  ToWork-0.8.0-linux-x64.deb
```

## Explicitly not claimed

This metadata and package evidence alone cannot establish a graphical
desktop session on native Linux hardware, a production model response, or
a successful in-place upgrade.
