# Local clients use a source-verified K Core/ACP pair. Keep Cargo as the Rust reference.
build:
    python3 scripts/kact/local.py build

[unix]
[positional-arguments]
code *args:
    @python3 scripts/kact/local.py code "$@"

[windows]
[positional-arguments]
code *args:
    #!powershell.exe -File
    python scripts/kact/local.py code @args
    exit $LASTEXITCODE

# Explicit Rust reference for compatibility tests. Never stage this pair for release.
[unix]
build-rust:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "${RUSTC_WRAPPER+x}" != x ] && command -v sccache >/dev/null 2>&1; then export RUSTC_WRAPPER=sccache; fi
    cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp

# Windows has no sh on PATH. powershell -File keeps the cargo exit code.
# An already-open terminal does not see a User PATH change, so point PROTOC
# at the installed compiler when `protoc` is not already resolvable.
[windows]
build-rust:
    #!powershell.exe -File
    $knownProtoc = Join-Path $env:LOCALAPPDATA "protoc\bin\protoc.exe"
    $resolved = Get-Command protoc -ErrorAction SilentlyContinue
    if ($resolved) {
        $env:PROTOC = $resolved.Source
    } elseif (Test-Path -LiteralPath $knownProtoc) {
        $env:PROTOC = $knownProtoc
        $env:PATH = "$(Split-Path -Parent $knownProtoc);$env:PATH"
    }
    if (-not (Test-Path Env:RUSTC_WRAPPER) -and (Get-Command sccache -ErrorAction SilentlyContinue)) { $env:RUSTC_WRAPPER = 'sccache' }
    cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Start the terminal, forwarding arguments without losing shell quoting.
[unix]
[positional-arguments]
code-rust *args: build-rust
    #!/usr/bin/env python3
    import json
    import os
    from pathlib import Path
    import subprocess
    import sys
    # A workspace .aster/config.acl is untrusted unless the host names it.
    # Opt into that local file when the user has not already set ASTER_CONFIG.
    if not os.environ.get("ASTER_CONFIG"):
        acl = Path(r"{{justfile_directory()}}") / ".aster" / "config.acl"
        if acl.is_file():
            os.environ["ASTER_CONFIG"] = str(acl.resolve())
    metadata = json.loads(subprocess.check_output(["cargo", "metadata", "--locked", "--offline", "--no-deps", "--format-version", "1"]))
    executable = Path(metadata["target_directory"]) / "debug" / ("aster.exe" if os.name == "nt" else "aster")
    os.execv(str(executable), [str(executable), *sys.argv[1:]])

# powershell.exe -File is one shebang argument, so spaced arguments stay intact.
[windows]
[positional-arguments]
code-rust *args: build-rust
    #!powershell.exe -File
    $ErrorActionPreference = 'Stop'
    $metadataJson = & cargo metadata --locked --offline --no-deps --format-version 1 | Out-String
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $metadata = $metadataJson | ConvertFrom-Json
    $executable = Join-Path $metadata.target_directory 'debug\aster.exe'
    if (-not (Test-Path -LiteralPath $executable)) {
        [Console]::Error.WriteLine("Build did not produce $executable")
        exit 1
    }
    # A workspace .aster/config.acl is untrusted unless the host names it.
    # Opt into that local file when the user has not already set ASTER_CONFIG.
    if ([string]::IsNullOrWhiteSpace($env:ASTER_CONFIG)) {
        $workspaceAcl = Join-Path "{{justfile_directory()}}" ".aster\config.acl"
        if (Test-Path -LiteralPath $workspaceAcl -PathType Leaf) {
            $env:ASTER_CONFIG = (Resolve-Path -LiteralPath $workspaceAcl).Path
        }
    }
    & $executable @args
    if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE }

# Launch the standalone Aster desktop client.
desktop:
    @test -f apps/desktop/justfile || git submodule update --init -- apps/desktop
    python3 scripts/kact/local.py desktop

towork:
    @test -f apps/work/justfile || git submodule update --init -- apps/work
    python3 scripts/kact/local.py work

build-towork:
    python3 scripts/kact/local.py work --build-only

# Compare standalone clients and verify their product identities.
desktop-shared-check:
    python3 scripts/desktop_shared.py

# Refresh only the listed product-independent sources in ToWork.
desktop-shared-sync:
    python3 scripts/desktop_shared.py --sync

# Build the two companion executables shared by Studio from this workspace.
build-companions:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "${RUSTC_WRAPPER+x}" != x ] && command -v sccache >/dev/null 2>&1; then export RUSTC_WRAPPER=sccache; fi
    cargo build --locked -p aster-acp -p aster-office-cli --features aster-acp/headless-search

# Build Studio and its companions apart from CLI/check/test artifacts.
build-studio $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'):
    #!/usr/bin/env bash
    set -euo pipefail
    feature="$(python3 apps/studio/scripts/studio_product.py "$slug" feature)"
    export ASTER_TENANT_SLUG="$slug"
    TAURI_CONFIG="$(python3 apps/studio/scripts/studio_product.py "$slug" tauri-config)"
    export TAURI_CONFIG
    if [ "${CARGO_TARGET_DIR+x}" != x ]; then
      CARGO_TARGET_DIR="$(python3 apps/studio/scripts/studio_product.py "$slug" dev-target)"
      export CARGO_TARGET_DIR
    fi
    TAURI_CONFIG="$(python3 apps/studio/scripts/studio_product.py "$slug" tauri-config --target-dir "$CARGO_TARGET_DIR")"
    export TAURI_CONFIG STUDIO_COMPANIONS_STAGED=1
    if [ "${RUSTC_WRAPPER+x}" != x ] && command -v sccache >/dev/null 2>&1; then export RUSTC_WRAPPER=sccache; fi
    # One feature graph keeps shared dependencies reusable across both stages.
    python3 apps/studio/scripts/document_assets.py "$CARGO_TARGET_DIR/debug/studio-resources/document"
    build_args=(build --locked -p aster-studio -p aster-acp -p aster-office-cli --no-default-features --features "aster-studio/$feature,aster-acp/default,aster-acp/headless-search,aster-office-cli/default")
    cargo "${build_args[@]}" --bin aster-acp --bin aster-office
    python3 apps/studio/scripts/studio_product.py "$slug" stage-companions
    cargo "${build_args[@]}" --bin Studio

# Removed permanently. Do not restore auto-allocated Studio fork windows.
fork:
    #!/usr/bin/env bash
    echo "just fork is removed; Studio fork windows are not allowed." >&2
    exit 1

# Start Studio with isolated renderer hot reload: Aster on 4318, ToYou on 4319.
# Default tenant is aster. `just studio toyou` starts the original ToWork product.
studio $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'):
    #!/usr/bin/env bash
    set -euo pipefail
    if ! [[ "${slug}" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
      echo "invalid tenant slug: ${slug}" >&2
      exit 1
    fi
    # The toolchain (node, cargo, bun) lives under $HOME and is only on PATH
    # after the profile block runs, which a shell opened earlier never saw.
    # Add it here so `just studio` works from any shell, not just a fresh one.
    for dir in "${HOME}/.local/node24/bin" "${HOME}/.cargo/bin" "${HOME}/.bun/bin"; do
      if [ -d "${dir}" ] && [[ ":${PATH}:" != *":${dir}:"* ]]; then
        PATH="${dir}:${PATH}"
      fi
    done
    export PATH
    if [ "$(id -u)" -eq 0 ]; then
      echo "warning: Studio is starting as root; the fcitx immodule cannot commit composed text for a non-session uid, so IME input will not work. Start it as the session user." >&2
    fi
    export ASTER_TENANT_SLUG="${slug}"
    # Daily use runs the production renderer: the rspack dev watcher and the
    # unminified React/HMR bundle keep several cores busy even when idle.
    # `just dev` explicitly opts back into hot reload when it is actually needed.
    export STUDIO_RENDERER_DEV="${STUDIO_RENDERER_DEV:-0}"
    cd apps/studio
    exec scripts/studio-shell.sh

# Start Studio through the X11/XIM input path.
# The host window is a GTK3 WebKitGTK webview that reaches the input method
# through the fcitx GTK immodule. That module is D-Bus bound to the session
# user, so the composed text only commits for the owner of the session bus;
# run any other way (for example as root) and the webview receives raw
# keystrokes, so typing "nihao" leaves "nihao" in the composer instead of
# "你好". The XIM bridge talks to the same input method over X11 instead, so
# it commits composed text for any client that can open the display.
# Measured on this host: fcitx module -> "nihao", XIM -> "你好".
studio-ime $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'):
    #!/usr/bin/env bash
    set -euo pipefail
    if ! [[ "${slug}" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
      echo "invalid tenant slug: ${slug}" >&2
      exit 1
    fi
    python3 apps/studio/scripts/studio_product.py "$slug" feature >/dev/null
    if [ "$(id -u)" -eq 0 ]; then
      echo "warning: Studio is starting as root; the XIM bridge still commits text, but the session input method is owned by another uid, so prefer the session user." >&2
    fi
    export ASTER_TENANT_SLUG="${slug}"
    export STUDIO_RENDERER_DEV="${STUDIO_RENDERER_DEV:-1}"
    export GDK_BACKEND=x11
    export GTK_IM_MODULE=xim
    export XMODIFIERS="${XMODIFIERS:-@im=fcitx}"
    cd apps/studio
    exec scripts/studio-shell.sh

[macos]
build-studio-release $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'):
    #!/usr/bin/env bash
    set -euo pipefail
    export ASTER_TENANT_SLUG="$slug"
    cd apps/studio
    exec pnpm package:host


# Install this checkout as a desktop application: a launcher entry plus the
# hicolor icon ladder under $XDG_DATA_HOME. Without it a dock has no entry to
# match the window against and paints a generic gear instead of the icon.
# On Kylin the compositor (kylin-wlcom) never reads the user tree; there run
# `just studio-desktop install-system` (with sudo), which writes the same pieces
# into /usr/share where the icon matcher is guaranteed to resolve them.
# `just studio-desktop remove` / `remove-system` undo it.
studio-desktop action='install':
    python3 apps/studio/scripts/studio-desktop.py {{action}}

# Refuse dirty Studio trees, ancestor gitlink rollbacks, and stash-restore tips.
studio-land-check:
    python3 scripts/studio_land_guard.py check

# Pinned renderer contracts for deferred disclosure, virtual list, and ModelSelector.
studio-contracts:
    python3 scripts/studio_land_guard.py contracts

# Desktop never inherits a Studio tenant from the caller's shell.
build-desktop:
    python3 scripts/kact/local.py desktop --build-only

[macos]
build-desktop-release:
    bash scripts/build-desktop-macos.sh

[macos]
build-towork-release:
    python3 scripts/build-desktop-acp.py darwin-arm64
    TOWORK_ACP="$PWD/target/desktop-acp/darwin-arm64/aster-acp" bash apps/work/scripts/build-macos.sh

# Start Aster Studio with renderer hot reload. `just dev:toyou` selects that tenant.
dev $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'):
    STUDIO_RENDERER_DEV=1 just studio "$slug"

# Start Aster Studio for this tenant. `just work:toyou` selects that tenant.
work $slug=env_var_or_default('ASTER_TENANT_SLUG', 'aster'): (studio slug)

# Named-YOLO hermetic Core/ACP/TUI e2e pack (paired bins; headed/live parked).
# Opt-in; does not change default CI. %≠Pass.
hermetic-perf-e2e *args:
    python3 scripts/verify-hermetic-perf-e2e.py {{args}}

# Backend spine recipes (up / up-ci / down / middleware-up / backend-test)
# were migrated to kense/incoming/spine. Client recipes only below.

# Isolated K development candidates. These jobs cannot upload a release.
k-doctor:
    python3 scripts/kact/candidate.py doctor

k-build:
    python3 scripts/kact/candidate.py build

k-tui-build out:
    python3 scripts/kact/local.py tui-build {{quote(out)}}

k-tui-test pair out="":
    python3 scripts/kact/local.py tui-test {{quote(pair)}} {{quote(out)}}

[unix]
[positional-arguments]
k-tui-inventory *args:
    @python3 scripts/kact/local.py tui-inventory "$@"

[windows]
[positional-arguments]
k-tui-inventory *args:
    #!powershell.exe -File
    python scripts/kact/local.py tui-inventory @args
    exit $LASTEXITCODE

[unix]
[positional-arguments]
k-tui-diff *args:
    @python3 scripts/kact/local.py tui-diff "$@"

[unix]
[positional-arguments]
k-tui-formal *args:
    @python3 scripts/kact/local.py tui-formal "$@"

[unix]
[positional-arguments]
k-tui-e2e *args:
    @python3 scripts/kact/local.py tui-e2e "$@"

[unix]
[positional-arguments]
k-tui-perf *args:
    @python3 scripts/kact/local.py tui-perf "$@"

[unix]
[positional-arguments]
k-tui-matrix *args:
    @python3 scripts/kact/local.py tui-matrix "$@"

[windows]
[positional-arguments]
k-tui-matrix *args:
    #!powershell.exe -File
    python scripts/kact/local.py tui-matrix @args
    exit $LASTEXITCODE

[unix]
[positional-arguments]
k-tui-qualify *args:
    @python3 scripts/kact/local.py tui-qualify "$@"

[unix]
[positional-arguments]
k-tui-live *args:
    @python3 scripts/kact/local.py tui-live "$@"

k-cli-pair pair="" cargo_target="target/k-cli-cargo":
    kact workflow_dispatch -W .kact/compare.yml -j cli-pair -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PAIR={{quote(pair)}} --env ASTER_K_CARGO_TARGET={{quote(cargo_target)}}

k-cli-matrix evidence previous="" rg_linux_x64="":
    kact workflow_dispatch -W .kact/compare.yml -j cli-matrix --env ASTER_K_RG_LINUX_X64={{quote(rg_linux_x64)}} -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_PREVIOUS={{quote(previous)}}

k-dist target="standard" product="both":
    kact workflow_dispatch -W .kact/compare.yml -j local-dist -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_TARGET={{quote(target)}} --env ASTER_K_PRODUCT={{quote(product)}}

k-cli-dist target pair:
    kact workflow_dispatch -W .kact/compare.yml -j cli-dist -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_TARGET={{quote(target)}} --env ASTER_K_PAIR={{quote(pair)}}

k-test:
    kact workflow_dispatch -W .kact/compare.yml -j smoke -P self-hosted=-self-hosted --action-offline-mode

k-unit:
    kact workflow_dispatch -W .kact/compare.yml -j unit -P self-hosted=-self-hosted --action-offline-mode

k-formal:
    kact workflow_dispatch -W .kact/compare.yml -j formal -P self-hosted=-self-hosted --action-offline-mode

k-quality-doctor: k-doctor k-bombadil-doctor

k-bombadil-doctor:
    python3 scripts/kact/bombadil.py --doctor

k-formal-native:
    kact workflow_dispatch -W .kact/compare.yml -j formal-native -P self-hosted=-self-hosted --action-offline-mode

k-formal-differential:
    kact workflow_dispatch -W .kact/compare.yml -j formal-differential -P self-hosted=-self-hosted --action-offline-mode

k-formal-state:
    kact workflow_dispatch -W .kact/compare.yml -j formal-state -P self-hosted=-self-hosted --action-offline-mode

k-formal-audit stable="target/k-quality/stable" rc="target/k-quality/rc":
    python3 scripts/kact/formal_audit.py {{quote(stable)}} {{quote(rc)}}

[private]
_k-quality action out app="desktop":
    kact workflow_dispatch -W .kact/compare.yml -j quality -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_ACTION={{quote(action)}} --env ASTER_K_APP={{quote(app)}} --env ASTER_K_EVIDENCE={{quote(out)}} --env ASTER_K_ANCHOR="${ASTER_K_ANCHOR:-}"

k-feature-inventory out="target/k-quality": (_k-quality "inventory" out)

k-quality-baseline out="target/k-quality": (_k-quality "baseline" out)

k-quality-report out="target/k-quality": (_k-quality "report" out)

k-bombadil-browser app out="target/k-quality": (_k-quality "browser" out app)

k-bombadil-terminal out="target/k-quality": (_k-quality "terminal" out)

k-bombadil-acp out="target/k-quality": (_k-quality "acp" out)

k-bombadil-sdk out="target/k-quality": (_k-quality "sdk" out)

k-bombadil-native out="target/k-quality": (_k-quality "native" out)

k-bombadil-all out="target/k-quality": (_k-quality "all" out)

k-quality-soak out="target/k-quality" pair="":
    kact workflow_dispatch -W .kact/compare.yml -j quality-soak -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(out)}} --env ASTER_K_PAIR={{quote(pair)}}

k-bombadil-audit out="target/k-quality": (_k-quality "audit" out)

k-windows-test:
    kact workflow_dispatch -W .kact/compare.yml -j windows-contracts -P self-hosted=-self-hosted --action-offline-mode

k-rank-fusion-live baseline candidate drivers evidence:
    kact workflow_dispatch -W .kact/compare.yml -j rank-fusion-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_BUILD={{quote(drivers)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-challenge anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-challenge -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_ANCHOR={{quote(anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}
k-rank-fusion anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j rank-fusion -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_ANCHOR={{quote(anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-test anchor="":
    kact workflow_dispatch -W .kact/compare.yml -j search-ranking -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_ANCHOR={{quote(anchor)}}

k-wire-test baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wire-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-state-test baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j state-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-test baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-retrieval-test acp_anchor baseline output:
    kact workflow_dispatch -W .kact/compare.yml -j retrieval -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_EVIDENCE={{quote(output)}}

k-fixtures acp_anchor tui_anchor output:
    kact workflow_dispatch -W .kact/compare.yml -j fixtures -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_TUI_ANCHOR={{quote(tui_anchor)}} --env ASTER_K_EVIDENCE={{quote(output)}}

k-replay group profile:
    kact workflow_dispatch -W .kact/compare.yml -j replay -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_GROUP={{quote(group)}} --env ASTER_K_PROFILE={{quote(profile)}}

# Live model use incurs provider usage. Only synthetic prompts and files are supplied.
k-live phase profile mode="start":
    kact workflow_dispatch -W .kact/compare.yml -j live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PHASE={{quote(phase)}} --env ASTER_K_PROFILE={{quote(profile)}} --env ASTER_K_RESUME={{quote(mode)}}

k-live-providers baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j live-providers -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-live-browser baseline candidate browser evidence:
    kact workflow_dispatch -W .kact/compare.yml -j live-browser -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_BROWSER={{quote(browser)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-live-report run output phases="primary features switch native-tui client-tui client-desktop protocols browser":
    kact workflow_dispatch -W .kact/compare.yml -j live-report -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_RUN={{quote(run)}} --env ASTER_K_EVIDENCE={{quote(output)}} --env ASTER_K_PHASES={{quote(phases)}}

k-live-audit evidence:
    kact workflow_dispatch -W .kact/compare.yml -j live-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-client-contracts anchor baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j client-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(anchor)}} --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-acp-contracts anchor baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j acp-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(anchor)}} --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-linkage archive pair evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-linkage -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BUILD={{quote(archive)}} --env ASTER_K_PAIR={{quote(pair)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-contract-receipts evidence:
    kact workflow_dispatch -W .kact/compare.yml -j contract-receipts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-replay-audit evidence:
    kact workflow_dispatch -W .kact/compare.yml -j replay-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-runtime-audit evidence:
    kact workflow_dispatch -W .kact/compare.yml -j runtime-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-browser-audit evidence:
    kact workflow_dispatch -W .kact/compare.yml -j browser-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-endurance profile seconds="259200":
    kact workflow_dispatch -W .kact/compare.yml -j endurance -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PROFILE={{quote(profile)}} --env ASTER_K_SECONDS={{quote(seconds)}}

k-package-live build evidence:
    kact workflow_dispatch -W .kact/compare.yml -j package-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BUILD={{quote(build)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-linux-live build evidence:
    kact workflow_dispatch -W .kact/compare.yml -j linux-runtime -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BUILD={{quote(build)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-release-test acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-release-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-test acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-contracts -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-live acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-cancel acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-cancel -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-collision acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-collision -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-moli core_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-moli -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(core_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-agent-protocol-render core_anchor archive evidence:
    kact workflow_dispatch -W .kact/compare.yml -j agent-protocol-render -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(core_anchor)}} --env ASTER_MOLI_ARCHIVE={{quote(archive)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-cascade baseline candidate archive evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-cascade -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_MOLI_ARCHIVE={{quote(archive)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-headless baseline candidate archive evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-headless -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_MOLI_ARCHIVE={{quote(archive)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-memory-top-proof source evidence:
    kact workflow_dispatch -W .kact/compare.yml -j memory-top-proof -P self-hosted=-self-hosted --action-offline-mode --env ASTER_MEMORY_RANK={{quote(source)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-memory-audit evidence:
    kact workflow_dispatch -W .kact/compare.yml -j memory-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-memory-benchmark baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j memory-benchmark -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wiki-multiplex baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wiki-multiplex -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-query-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-query-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-validation-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-validation-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-dispatch-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-dispatch-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-live-audit evidence baseline_sha256 build:
    kact workflow_dispatch -W .kact/compare.yml -j search-live-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_SEARCH_SHA={{quote(baseline_sha256)}} --env ASTER_SEARCH_BUILD={{quote(build)}}

k-search-rank-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-rank-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-limits-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-limits-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-stream-end-replay binary evidence:
    kact workflow_dispatch -W .kact/compare.yml -j stream-end-replay -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_STREAM_BINARY={{quote(binary)}}

k-stream-end-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j stream-end-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wiki-query-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wiki-query-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wiki-sessions baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wiki-sessions -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wiki-permissions baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wiki-permissions -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-local-notes-trace baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j local-notes-trace -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-memory-overlap baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j memory-overlap -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-recall-live baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j recall-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-memory-live baseline candidate fixture evidence:
    kact workflow_dispatch -W .kact/compare.yml -j memory-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_FIXTURE={{quote(fixture)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wiki-retry-proof evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wiki-retry-proof -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-source-pin-proof evidence:
    kact workflow_dispatch -W .kact/compare.yml -j source-pin-proof -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-stream-end-proof evidence:
    kact workflow_dispatch -W .kact/compare.yml -j stream-end-proof -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-frame-proof evidence:
    kact workflow_dispatch -W .kact/compare.yml -j frame-proof -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-retention-controls baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j retention-controls -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-eof-contract baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j eof-contract -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-frame-benchmark baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j frame-benchmark -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-circuit baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-circuit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-health-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-health-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-interstitial baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-interstitial -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-retry baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-retry -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-first baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-first -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-weights baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-weights -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-settings baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-settings -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-html-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-html-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-search-diagnostics baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-diagnostics -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-moli-archive archive evidence:
    kact workflow_dispatch -W .kact/compare.yml -j moli-archive -P self-hosted=-self-hosted --action-offline-mode --env ASTER_MOLI_ARCHIVE={{quote(archive)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-test acp_anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j sdk -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-usage-live acp_anchor evidence repeats="3":
    kact workflow_dispatch -W .kact/compare.yml -j sdk-usage-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_REPEATS={{quote(repeats)}}

k-sdk-live acp_anchor evidence repeats="3":
    kact workflow_dispatch -W .kact/compare.yml -j sdk-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_REPEATS={{quote(repeats)}}

k-sdk-report run output:
    kact workflow_dispatch -W .kact/compare.yml -j sdk-report -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_RUN={{quote(run)}} --env ASTER_K_EVIDENCE={{quote(output)}}

k-account-live build evidence:
    kact workflow_dispatch -W .kact/compare.yml -j account-runtime -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BUILD={{quote(build)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-wine-live build evidence:
    kact workflow_dispatch -W .kact/compare.yml -j wine-runtime -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BUILD={{quote(build)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

ab-protocol:
    kact workflow_dispatch -W .kact/compare.yml -j compare -P self-hosted=-self-hosted --action-offline-mode

k-release-test:
    kact workflow_dispatch -W .kact/compare.yml -j inventory-tests -P self-hosted=-self-hosted --action-offline-mode

k-cross target:
    kact workflow_dispatch -W .kact/compare.yml -j cross --matrix target:{{quote(target)}} -P self-hosted=-self-hosted --action-offline-mode

[macos]
k-desktop-build target pair evidence:
    kact workflow_dispatch -W .kact/compare.yml -j desktop-build -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_TARGET={{quote(target)}} --env ASTER_K_PAIR={{quote(pair)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

[macos]
ab-desktop-companions baseline baseline_sha256:
    kact workflow_dispatch -W .kact/compare.yml -j desktop -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_BASELINE_SHA256={{quote(baseline_sha256)}}

k-release-check product version stage readback:
    kact workflow_dispatch -W .kact/compare.yml -j inventory -P self-hosted=-self-hosted --action-offline-mode --env ASTER_PRODUCT={{quote(product)}} --env ASTER_VERSION={{quote(version)}} --env ASTER_STAGE={{quote(stage)}} --env ASTER_READBACK={{quote(readback)}}

k-acp-readback rehearsal evidence:
    kact workflow_dispatch -W .kact/compare.yml -j acp-readback -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_REHEARSAL={{quote(rehearsal)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-stage-acp runs:
    kact workflow_dispatch -W .kact/compare.yml -j stage-acp -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_RUNS={{quote(runs)}}

k-entry-test baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j entrypoints -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-pack-cli pair evidence:
    kact workflow_dispatch -W .kact/compare.yml -j pack-cli -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PAIR={{quote(pair)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-stage-cli packages evidence:
    kact workflow_dispatch -W .kact/compare.yml -j stage-cli -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PACKAGES={{quote(packages)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-acp-runtime-audit evidence baseline_sha256:
    kact workflow_dispatch -W .kact/compare.yml -j acp-runtime-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_BASELINE_SHA256={{quote(baseline_sha256)}}

k-search-deadline-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j search-deadline-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-protocol-breakdown evidence report:
    kact workflow_dispatch -W .kact/compare.yml -j protocol-breakdown -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_OUTPUT_REPORT={{quote(report)}}

k-output-audit evidence report:
    kact workflow_dispatch -W .kact/compare.yml -j output-audit -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_OUTPUT_REPORT={{quote(report)}}

k-mixed-provider-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j mixed-provider-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-bocha-reference output:
    kact workflow_dispatch -W .kact/compare.yml -j bocha-reference -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(output)}}

k-desktop-rpc-trace baseline candidate host python browsers evidence:
    kact workflow_dispatch -W .kact/compare.yml -j desktop-rpc-trace -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_BASELINE={{quote(baseline)}} --env ASTER_K_CANDIDATE={{quote(candidate)}} --env ASTER_K_HOST={{quote(host)}} --env ASTER_K_PYTHON={{quote(python)}} --env PLAYWRIGHT_BROWSERS_PATH={{quote(browsers)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-cache-delta-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j cache-delta-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-bocha-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j bocha-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-gateway-readiness-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j gateway-readiness-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-gateway-mix-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j gateway-mix-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-gateway-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j gateway-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-anysearch-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j anysearch-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-tavily-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tavily-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-tavily-body-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tavily-body-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-anysearch-recovery-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j anysearch-recovery-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-anysearch-errors-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j anysearch-errors-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-anysearch-limit-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j anysearch-limit-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-tavily-limit-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tavily-limit-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-tavily-cascade-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tavily-cascade-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-meter acp_anchor evidence repeats="3":
    kact workflow_dispatch -W .kact/compare.yml -j sdk-meter -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(acp_anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_REPEATS={{quote(repeats)}}

k-firecrawl-reference output:
    kact workflow_dispatch -W .kact/compare.yml -j firecrawl-reference -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(output)}}

k-firecrawl-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j firecrawl-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-tinyfish-reference output:
    kact workflow_dispatch -W .kact/compare.yml -j tinyfish-reference -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(output)}}

k-tinyfish-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tinyfish-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-cloud-search-reference output:
    kact workflow_dispatch -W .kact/compare.yml -j cloud-search-reference -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_EVIDENCE={{quote(output)}}

k-cloud-search-live baseline candidate evidence:
    kact workflow_dispatch -W .kact/compare.yml -j cloud-search-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-probe-build anchor evidence:
    kact workflow_dispatch -W .kact/compare.yml -j sdk-probe-build -P self-hosted=-self-hosted --action-offline-mode --env ASTER_ACP_ANCHOR={{quote(anchor)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-identifiers prior next evidence repeats="6":
    kact workflow_dispatch -W .kact/compare.yml -j sdk-identifiers -P self-hosted=-self-hosted --action-offline-mode --env ASTER_PRIOR={{quote(prior)}} --env ASTER_NEXT={{quote(next)}} --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_REPEATS={{quote(repeats)}}

k-package-set prefix matrix mac windows evidence:
    kact workflow_dispatch -W .kact/compare.yml -j package-set -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PREFIX={{quote(prefix)}} --env ASTER_K_MATRIX={{quote(matrix)}} --env ASTER_K_MAC={{quote(mac)}} --env ASTER_K_WINDOWS={{quote(windows)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-sdk-frozen-live probe prior evidence repeats="3":
    kact workflow_dispatch -W .kact/compare.yml -j sdk-frozen-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PROBE={{quote(probe)}} --env ASTER_K_PRIOR={{quote(prior)}} --env ASTER_K_EVIDENCE={{quote(evidence)}} --env ASTER_K_REPEATS={{quote(repeats)}}

k-tui-symbol-probe profile evidence:
    kact workflow_dispatch -W .kact/compare.yml -j tui-symbol-probe -P self-hosted=-self-hosted --action-offline-mode --env ASTER_K_PROFILE={{quote(profile)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}

k-language-service-live baseline candidate lsp evidence:
    kact workflow_dispatch -W .kact/compare.yml -j language-service-live -P self-hosted=-self-hosted --action-offline-mode --env ASTER_SEARCH_A={{quote(baseline)}} --env ASTER_SEARCH_B={{quote(candidate)}} --env ASTER_K_LSP={{quote(lsp)}} --env ASTER_K_EVIDENCE={{quote(evidence)}}
