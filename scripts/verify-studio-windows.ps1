# Run in an interactive, clean Windows VM without the source checkout.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$ArtifactDir)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-InstalledBundleEvidence {
    param([string]$InstallDir, [PSCustomObject]$Candidate, [string[]]$ExecutablePaths)

    $tenantInfo = Join-Path $InstallDir 'tenant\aster\INFO.md'
    $tenantHash = (Get-FileHash -LiteralPath $tenantInfo -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($tenantHash -cne $Candidate.tenantInfoSha256) {
        throw 'Installed tenant resource differs from the locked build source.'
    }

    $binaries = [ordered]@{}
    foreach ($name in $ExecutablePaths) {
        $relative = $name.Replace('/', [IO.Path]::DirectorySeparatorChar)
        $hash = (Get-FileHash -LiteralPath (Join-Path $InstallDir $relative) -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -cne $Candidate.binaries.PSObject.Properties[$name].Value) {
            throw "Installed executable differs from the verified installer: $name"
        }
        $binaries[$name] = $hash
    }

    $documentRoot = Join-Path $InstallDir 'document'
    $manifestPath = Join-Path $documentRoot 'manifest.json'
    $manifestHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($manifestHash -cne $Candidate.documentManifestSha256) {
        throw 'Installed document manifest differs from the verified installer.'
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $entries = @($manifest.files.PSObject.Properties)
    $assets = @(Get-ChildItem -LiteralPath $documentRoot -Recurse -File -Force |
        Where-Object { $_.FullName -cne $manifestPath })
    if ($entries.Count -ne $Candidate.documentFilesVerified -or $assets.Count -ne $entries.Count) {
        throw 'Installed document file count differs from the verified installer.'
    }
    foreach ($asset in $assets) {
        $relative = $asset.FullName.Substring($documentRoot.Length + 1).Replace('\', '/')
        $entry = $manifest.files.PSObject.Properties[$relative]
        if ($null -eq $entry -or $entry.Name -cne $relative -or
            (Get-FileHash -LiteralPath $asset.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $entry.Value) {
            throw "Installed document file differs from the verified installer: $relative"
        }
    }

    return [ordered]@{
        tenantInfoSha256 = $tenantHash
        documentManifestSha256 = $manifestHash
        documentFilesVerified = $assets.Count
        binaries = $binaries
    }
}

$artifactItem = Get-Item -LiteralPath $ArtifactDir
if ($artifactItem -isnot [IO.DirectoryInfo]) { throw 'ArtifactDir must be a directory.' }
$directory = $artifactItem.FullName
$evidencePath = Join-Path $directory 'studio-windows-smoke.json'
$evidence = [ordered]@{
    status = 'Failed'
    buildCommit = $null
    studioCommit = $null
    installer = $null
    installerSha256 = $null
    installerSignatureStatus = $null
    windowsVersion = [Environment]::OSVersion.Version.ToString()
    installExitCode = $null
    tenantInfoSha256 = $null
    documentManifestSha256 = $null
    documentFilesVerified = $null
    binaries = $null
    shortcut = $null
    studioPid = $null
    mainWindowTitle = $null
    settingsOpenedAndReturned = $false
    error = $null
    finishedAtUtc = $null
}

try {
    $manifestPath = Join-Path $directory 'studio-windows-candidate.json'
    $candidate = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($field in @('buildCommit', 'studioCommit', 'installer', 'sha256', 'tenantInfoSha256', 'documentManifestSha256')) {
        $value = $candidate.PSObject.Properties[$field]
        if ($null -eq $value -or $value.Value -isnot [string]) {
            throw "Candidate manifest requires a string '$field'."
        }
    }
    if ($candidate.buildCommit -notmatch '\A[0-9a-f]{40}\z' -or $candidate.studioCommit -notmatch '\A[0-9a-f]{40}\z') {
        throw 'Candidate manifest must name full parent and Studio build commits.'
    }
    foreach ($field in @('sha256', 'tenantInfoSha256', 'documentManifestSha256')) {
        if ($candidate.$field -cnotmatch '\A[0-9a-f]{64}\z') {
            throw "Candidate manifest requires a SHA-256 digest for '$field'."
        }
    }
    $documentCount = $candidate.PSObject.Properties['documentFilesVerified']
    if ($null -eq $documentCount -or $documentCount.Value -isnot [int] -or $documentCount.Value -lt 1) {
        throw 'Candidate manifest requires a positive document file count.'
    }
    $manifestBinaries = $candidate.PSObject.Properties['binaries']
    if ($null -eq $manifestBinaries -or $manifestBinaries.Value -isnot [PSCustomObject]) {
        throw 'Candidate manifest requires executable hashes.'
    }
    $executablePaths = @('Studio.exe', 'agent/aster-acp.exe', 'agent/aster-office.exe')
    foreach ($name in $executablePaths) {
        $value = $manifestBinaries.Value.PSObject.Properties[$name]
        if ($null -eq $value -or $value.Value -isnot [string] -or $value.Value -cnotmatch '\A[0-9a-f]{64}\z') {
            throw "Candidate manifest requires a SHA-256 digest for '$name'."
        }
    }
    if ($candidate.installer -notmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*-setup\.exe\z') {
        throw 'Candidate installer must name a single NSIS *-setup.exe file in ArtifactDir.'
    }
    $evidence.buildCommit = $candidate.buildCommit
    $evidence.studioCommit = $candidate.studioCommit
    $evidence.installer = $candidate.installer
    $installer = Join-Path $directory $candidate.installer
    $evidence.installerSha256 = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($evidence.installerSha256 -ne $candidate.sha256) {
        throw 'Candidate installer SHA-256 does not match the build manifest.'
    }
    $evidence.installerSignatureStatus = (Get-AuthenticodeSignature -LiteralPath $installer).Status.ToString()
    if ($evidence.installerSignatureStatus -cne 'Valid') {
        throw "Candidate installer must have a valid Authenticode signature. Windows reported $($evidence.installerSignatureStatus)."
    }

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or
        -not [Environment]::UserInteractive -or (Get-Process -Id $PID).SessionId -eq 0) {
        throw 'Smoke requires an interactive Windows desktop in a clean VM.'
    }
    $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
    $roamingAppData = [Environment]::GetFolderPath('ApplicationData')
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    $programs = [Environment]::GetFolderPath('Programs')
    if (-not ($localAppData -and $roamingAppData -and $desktop -and $programs)) {
        throw 'Windows did not resolve the current user desktop and profile folders.'
    }
    $installDir = Join-Path $localAppData 'Aster'
    $shortcuts = @((Join-Path $desktop 'Aster.lnk'), (Join-Path $programs 'Aster.lnk'))
    $existingPaths = @($installDir, (Join-Path $roamingAppData 'Aster')) + $shortcuts
    foreach ($folder in @($localAppData, $roamingAppData)) {
        $existingPaths += Join-Path $folder 'dev.aster.studio'
        $existingPaths += Join-Path $folder 'dev.aster.studio.aster'
    }
    foreach ($path in $existingPaths) {
        if (Test-Path -LiteralPath $path) { throw "Clean VM required; found existing Aster state: $path" }
    }
    if (Get-Process -Name Studio -ErrorAction SilentlyContinue) { throw 'Close Studio and start from a clean VM snapshot.' }
    foreach ($name in @('ASTER_TENANT_SLUG', 'ASTER_STUDIO_INSTANCE', 'STUDIO_RENDERER_DEV', 'STUDIO_RENDERER_DIST', 'APPDIR')) {
        if (Test-Path -LiteralPath "Env:$name") { throw "Clean VM required; unset $name before running." }
    }

    Write-Host 'Use the normal installer defaults. On the final page, uncheck Run Aster; the test will launch the installed shortcut.'
    $setup = Start-Process -FilePath $installer -PassThru
    if (-not $setup.WaitForExit(900000)) { throw 'Timed out waiting for the interactive installer to finish.' }
    $evidence.installExitCode = $setup.ExitCode
    if ($setup.ExitCode -ne 0) { throw "NSIS installer exited with code $($setup.ExitCode)." }

    $exe = Join-Path $installDir 'Studio.exe'
    $bundleEvidence = Get-InstalledBundleEvidence -InstallDir $installDir -Candidate $candidate -ExecutablePaths $executablePaths
    foreach ($field in $bundleEvidence.Keys) {
        $evidence[$field] = $bundleEvidence[$field]
    }

    $shortcutPath = $shortcuts | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $shortcutPath) { throw 'No installer-created Aster desktop or Start menu shortcut found.' }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    if ($shortcut.TargetPath -ne $exe -or $shortcut.Arguments) { throw 'The default shortcut must target the installed Studio.exe without arguments.' }
    if (Get-Process -Name Studio -ErrorAction SilentlyContinue) { throw 'Studio started before the shortcut test; rerun from a clean snapshot with Run Aster unchecked.' }
    $evidence.shortcut = $shortcutPath
    Start-Process -FilePath $shortcutPath

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        $studio = Get-Process -Name Studio -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $exe -and $_.MainWindowHandle -ne [IntPtr]::Zero } |
            Select-Object -First 1
        if ($studio) { break }
        Start-Sleep -Milliseconds 500
    } while ($deadline.Elapsed.TotalSeconds -lt 90)
    if (-not $studio) { throw 'Installed Studio did not open a main window from its shortcut within 90 seconds.' }
    $evidence.studioPid = $studio.Id
    $evidence.mainWindowTitle = $studio.MainWindowTitle
    $confirmed = Read-Host 'In Aster, check that the workbench renders, open Settings, and return to the workbench. Type PASS only if all three worked'
    if ($confirmed -cne 'PASS') { throw 'Operator did not confirm a usable workbench.' }
    $studio.Refresh()
    if ($studio.HasExited -or $studio.MainWindowHandle -eq [IntPtr]::Zero) { throw 'Installed Studio window did not remain open.' }
    $evidence.settingsOpenedAndReturned = $true
    $evidence.status = 'Passed'
} catch {
    $evidence.error = $_.Exception.Message
    throw
} finally {
    $evidence.finishedAtUtc = [DateTime]::UtcNow.ToString('o')
    [IO.File]::WriteAllText($evidencePath, ($evidence | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    Write-Host "$($evidence.status): $evidencePath"
}
