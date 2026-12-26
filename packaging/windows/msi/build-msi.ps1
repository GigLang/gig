# Build Windows .msi installers on native Windows CI using WiX Toolset v4/v5.
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path "$PSScriptRoot\..\..\..").Path
$ZonContent = Get-Content "$RepoRoot\build.gig.zon" -Raw
if ($env:GIG_VERSION) {
    $Version = $env:GIG_VERSION
} elseif ($ZonContent -match '\.version\s*=\s*"([^"]+)"') {
    $Version = $Matches[1]
} else {
    throw "Unable to determine GIG_VERSION from build.gig.zon"
}

$ReleaseDir = if ($env:RELEASE_DIR) { $env:RELEASE_DIR } else { "$RepoRoot\release\v$Version" }
$BuildRoot = if ($env:BUILD_ROOT) { $env:BUILD_ROOT } else { "$RepoRoot\build-release" }
$Arches = if ($env:MSI_ARCHES) { $env:MSI_ARCHES -split '\s+' } else { @("x86_64", "arm64") }

New-Item -ItemType Directory -Force -Path $ReleaseDir | Out-Null

foreach ($Arch in $Arches) {
    if ($Arch -eq "x86_64") {
        $ArchiveId = "x86_64-windows"
        $WixArch = "x64"
    } elseif ($Arch -eq "arm64" -or $Arch -eq "aarch64") {
        $Arch = "arm64"
        $ArchiveId = "aarch64-windows"
        $WixArch = "arm64"
    } else {
        throw "Unsupported MSI architecture: $Arch"
    }

    $BundleDir = "$BuildRoot\$ArchiveId\gig-$ArchiveId-$Version"
    if (-not (Test-Path "$BundleDir\gig.exe")) {
        throw "Missing prebuilt bundle at $BundleDir"
    }

    $OutMsi = "$ReleaseDir\gig-$Version-$Arch.msi"
    & wix build `
        -arch $WixArch `
        -d "Version=$Version" `
        -d "BundleDir=$BundleDir" `
        -o $OutMsi `
        "$RepoRoot\packaging\windows\msi\gig-wix4.wxs"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    $Hash = (Get-FileHash -Algorithm SHA256 -Path $OutMsi).Hash.ToLower()
    $Base = Split-Path $OutMsi -Leaf
    "$Hash  $Base`n" | Set-Content -NoNewline -Encoding ASCII "$OutMsi.sha256"
    Write-Output "==> Produced $OutMsi"
}
