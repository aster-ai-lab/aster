# Build the selected x64 NSIS installer with the bundled K companion.
param([switch]$ToWork)
$ErrorActionPreference = 'Stop'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Expected x64 Windows' }
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    python scripts/build-desktop-acp.py win32-x64
    if ($LASTEXITCODE) { throw 'ACP build failed' }
    python scripts/build-desktop-host.py win32-x64
    if ($LASTEXITCODE) { throw 'K Desktop Host build failed' }
    $target = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'target' }
    $acp = (Resolve-Path 'target\desktop-acp\win32-x64\aster-acp.exe').Path
    $kHost = (Resolve-Path 'target\desktop-host\win32-x64\aster-desktop-host.exe').Path
    $identity = & $acp --build-id
    if ($LASTEXITCODE -or $identity -cnotmatch '^aster-cli-pair-v1:[a-f0-9]{40}:x86_64-pc-windows-msvc$') {
        throw 'Missing ACP build identity'
    }

    bun install --no-save --filter '@aster-ai-lab/office'
    if ($LASTEXITCODE) { throw 'Office dependency installation failed' }
    bash -c 'cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build'
    if ($LASTEXITCODE) { throw 'Office build failed' }
    if ($ToWork) {
        $previous = $env:TOWORK_ACP
        try {
            $env:TOWORK_ACP = $acp
            $env:TOWORK_K_HOST = $kHost
            & ./apps/work/scripts/build-windows.ps1
        } finally {
            $env:TOWORK_ACP = $previous
            $env:TOWORK_K_HOST = $null
        }
        return
    }
    $engineDir = Join-Path $target 'release\desktop-engine'
    python scripts/prepare_desktop_engine.py windows $engineDir
    if ($LASTEXITCODE) { throw 'AsterDive staging failed' }
    $engine = (Resolve-Path (Join-Path $engineDir 'asterdive.exe')).Path
    pnpm.cmd --dir apps/desktop/apps/web build
    if ($LASTEXITCODE) { throw 'Web build failed' }
    $desktopTarget = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'apps/desktop/target' }
    $config = Join-Path ([IO.Path]::GetTempPath()) ('aster-' + [guid]::NewGuid().ToString() + '.json')
    try {
        $overrides = @{ bundle = @{ resources = @{ $acp = 'aster-acp.exe'; $kHost = 'aster-desktop-host.exe'; $engine = 'asterdive.exe' } } }
        [IO.File]::WriteAllText($config, ($overrides | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
        Set-Location apps/desktop/apps/desktop
        pnpm.cmd dlx '@tauri-apps/cli@2.12.6' build --ci --bundles nsis --config $config -- --locked
        if ($LASTEXITCODE) { throw 'NSIS bundle failed' }
        Set-Location (Split-Path -Parent $PSScriptRoot)
        python scripts/check_desktop_office.py (Join-Path $desktopTarget 'release/Aster.exe')
        if ($LASTEXITCODE) { throw 'Embedded Office validation failed' }
    } finally {
        Remove-Item -LiteralPath $config -ErrorAction SilentlyContinue
    }
} finally {
    Pop-Location
}
