# Build the Gig release archive for aarch64-windows on native Windows PowerShell.
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
$ZonContent = Get-Content "$RepoRoot\build.zig.zon" -Raw
if ($env:GIG_VERSION) {
    $Version = $env:GIG_VERSION
} elseif ($ZonContent -match '\.version\s*=\s*"([^"]+)"') {
    $Version = $Matches[1]
} else {
    throw "Unable to determine GIG_VERSION from build.zig.zon"
}

$Zig = if ($env:ZIG) { $env:ZIG } else { "zig" }
$Target = if ($env:GIG_TARGET) { $env:GIG_TARGET } else { "aarch64-windows-gnu" }
$Mcpu = if ($env:MCPU) { $env:MCPU } else { "baseline" }
$ArchiveId = "aarch64-windows"
$ReleaseDir = if ($env:RELEASE_DIR) { $env:RELEASE_DIR } else { "$RepoRoot\release\v$Version" }
$StageRoot = "$RepoRoot\build-release\$ArchiveId"
$BundleName = "gig-$ArchiveId-$Version"
$PrefixDir = "$StageRoot\$BundleName"

New-Item -ItemType Directory -Force -Path $ReleaseDir, $StageRoot | Out-Null
if (Test-Path $PrefixDir) { Remove-Item -Recurse -Force $PrefixDir }

$env:ZIG_GLOBAL_CACHE_DIR = "$StageRoot\.zig-global-cache"
& $Zig build install `
    --prefix $PrefixDir `
    --cache-dir "$StageRoot\.zig-cache" `
    -Dtarget="$Target" `
    -Dcpu="$Mcpu" `
    -Doptimize=ReleaseFast `
    -Dstrip `
    -Dflat `
    -Dversion-string="$Version"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$ZipPath = "$ReleaseDir\$BundleName.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path $PrefixDir -DestinationPath $ZipPath -Force

$Hash = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLower()
"$Hash  $BundleName.zip`n" | Set-Content -NoNewline -Encoding ASCII "$ZipPath.sha256"
Write-Output "==> Produced $ZipPath"
