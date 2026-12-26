# Build the Gig release archive for aarch64-windows on native Windows PowerShell via CMake.
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
$ZonContent = Get-Content "$RepoRoot\build.gig.zon" -Raw
if ($env:GIG_VERSION) {
    $Version = $env:GIG_VERSION
} elseif ($ZonContent -match '\.version\s*=\s*"([^"]+)"') {
    $Version = $Matches[1]
} else {
    throw "Unable to determine GIG_VERSION from build.gig.zon"
}

$ArchiveId = "aarch64-windows"
$ReleaseDir = if ($env:RELEASE_DIR) { $env:RELEASE_DIR } else { "$RepoRoot\release\v$Version" }
$BuildRoot = if ($env:BUILD_ROOT) { $env:BUILD_ROOT } else { "$RepoRoot\build-release" }
$StageRoot = "$BuildRoot\$ArchiveId"
$BundleName = "gig-$ArchiveId-$Version"
$PrefixDir = "$StageRoot\$BundleName"
$CmakeBuildDir = "$StageRoot\cmake-build"

New-Item -ItemType Directory -Force -Path $ReleaseDir, $StageRoot | Out-Null
if (Test-Path $PrefixDir) { Remove-Item -Recurse -Force $PrefixDir }
if (Test-Path $CmakeBuildDir) { Remove-Item -Recurse -Force $CmakeBuildDir }

$CmakeArgs = @(
    "-B", $CmakeBuildDir,
    "-S", $RepoRoot,
    "-DCMAKE_BUILD_TYPE=Release",
    "-DCMAKE_INSTALL_PREFIX=$PrefixDir",
    "-DGIG_HOST_TARGET=$ArchiveId",
    "-DGIG_FLAT=ON"
)
if ($env:CC) {
    $CmakeArgs += "-DCMAKE_C_COMPILER=$($env:CC)"
}

& cmake @CmakeArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

& cmake --build $CmakeBuildDir --config Release --parallel
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

& cmake --install $CmakeBuildDir --config Release
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$ZipPath = "$ReleaseDir\$BundleName.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path $PrefixDir -DestinationPath $ZipPath -Force

$Hash = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLower()
"$Hash  $BundleName.zip`n" | Set-Content -NoNewline -Encoding ASCII "$ZipPath.sha256"
Write-Output "==> Produced $ZipPath"
