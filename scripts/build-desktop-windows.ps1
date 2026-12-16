# Build the x64 NSIS installer with the same bundled ACP used for local sessions.
$ErrorActionPreference = 'Stop'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Expected x64 Windows' }
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    cargo build --locked --release -p aster-acp --bin aster-acp
    if ($LASTEXITCODE) { throw 'ACP build failed' }
    $target = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'target' }
    $acp = (Resolve-Path (Join-Path $target 'release\aster-acp.exe')).Path
    $identity = & $acp --build-id
    if ($LASTEXITCODE -or !$identity) { throw 'Missing ACP build identity' }

    pnpm.cmd --dir apps/desktop/apps/web build
    if ($LASTEXITCODE) { throw 'Web build failed' }
    $config = Join-Path ([IO.Path]::GetTempPath()) ('aster-' + [guid]::NewGuid().ToString() + '.json')
    try {
        $overrides = @{ bundle = @{ resources = @{ $acp = 'aster-acp.exe' } } }
        [IO.File]::WriteAllText($config, ($overrides | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
        Set-Location apps/desktop/apps/desktop
        pnpm.cmd dlx '@tauri-apps/cli@2.12.6' build --ci --bundles nsis --config $config -- --locked
        if ($LASTEXITCODE) { throw 'NSIS bundle failed' }
    } finally {
        Remove-Item -LiteralPath $config -ErrorAction SilentlyContinue
    }
} finally {
    Pop-Location
}
