# Kylin V10 SP1 2503 compatibility investigation (#411)

## Dependency boundary

The report concerns Desktop 0.7.6 on x86-64. On macOS arm64 I checked
the Linux graph of the Desktop submodule pinned at `e434e04`. From a
source snapshot with the same Cargo.lock as that commit I ran
`cargo tree --offline --locked --target x86_64-unknown-linux-gnu -p aster-desktop -i glib-sys -e features`.
It resolved glib-sys 0.18.1 with v2_70 enabled. The corresponding native
dependency declarations in the locked crates are as follows.

| Crate | pkg-config dependency |
| --- | --- |
| glib-sys 0.18.1 with v2_70 | glib-2.0 >= 2.70 |
| webkit2gtk-sys 2.0.2 | webkit2gtk-4.1 |
| javascriptcore-rs-sys 1.1.1 | javascriptcoregtk-4.1 |
| soup3-sys 0.5.0 | libsoup-3.0 |

The reporter's GLib 2.64.6, WebKitGTK 4.0 and Soup 2.4 cannot satisfy
this graph. Changing PKG_CONFIG_PATH, relabeling a .pc file or changing
only the CLI glibc baseline leaves genuine ABI requirements unmet.
`gh release view v0.7.7 --json assets` showed macOS and Windows installers
and no Linux Desktop installer.

## Existing packaging path

The separate Studio host at `4972a226` has a Kylin Flatpak pipeline under
`apps/studio/scripts/kylin-flatpak`. Its package-bundle.sh targets
`org.gnome.Platform//50`, checks executable dependencies and input
modules in the runtime, and verifies host, ACP, Office and renderer assets
before export. A previous [Linux window test](../../studio/2026-12-03-linux-system-titlebar/OUTCOME.md)
covers a different build. The Flatpak runtime and app both need to be available
on the target. A CLI tarball cannot serve as the graphical installation.

- `python3 tests/kylin_input_method.py` ran 11 tests, 9 passed and 2 skipped.
- `python3 apps/studio/scripts/kylin-flatpak/test_delivery.py` passed 24/24.
- `docker image inspect aster-kylin-build:24.04` failed with no such image.
  The local Docker engine reports aarch64. No qualified x86-64 build
  environment or Kylin desktop was available.

## Required native validation

Verify the candidate's identity, runtime and checksum on the reported stock
system. Start a normal user session without replacing system GTK, open a
project with a non-ASCII path, type Chinese text, create a conversation,
exit, relaunch and resume it. Record the package and runtime commits,
kernel, distribution build, input method, results and redacted failure logs.
Keep the issue open pending a distributable candidate and this test.

## Explicitly not claimed

No Kylin installation, GUI smoke test, release, or compatibility of the
0.7.x Desktop binary with the Studio Flatpak runtime was established.
