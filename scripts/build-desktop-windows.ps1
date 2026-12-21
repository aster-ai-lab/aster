# Build the x64 NSIS installer with the same bundled ACP used for local sessions.
$ErrorActionPreference = 'Stop'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Expected x64 Windows' }
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    cargo build --locked --release -p aster-acp --bin aster-acp
    if ($LASTEXITCODE) { throw 'ACP build failed' }
    $target = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'target' }
    $acp = (Resolve-Path (Join-Path $target 'release\aster-acp.exe')).Path
    $engineDir = Join-Path $target 'release\desktop-engine'
    python scripts/prepare_desktop_engine.py windows $engineDir
    if ($LASTEXITCODE) { throw 'AsterDive staging failed' }
    $engine = (Resolve-Path (Join-Path $engineDir 'asterdive.exe')).Path
    $identity = & $acp --build-id
    if ($LASTEXITCODE -or !$identity) { throw 'Missing ACP build identity' }

    bun install --no-save --filter '@aster-ai-lab/office'
    if ($LASTEXITCODE) { throw 'Office dependency installation failed' }
    bash -c 'cd packages/office && OFFICE_KERNEL_REQUIRED=1 bun run build'
    if ($LASTEXITCODE) { throw 'Office build failed' }
    pnpm.cmd --dir apps/desktop/apps/web build
    if ($LASTEXITCODE) { throw 'Web build failed' }
    $desktopTarget = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'apps/desktop/target' }
    $config = Join-Path ([IO.Path]::GetTempPath()) ('aster-' + [guid]::NewGuid().ToString() + '.json')
    try {
        $overrides = @{ bundle = @{ resources = @{ $acp = 'aster-acp.exe'; $engine = 'asterdive.exe' } } }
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
