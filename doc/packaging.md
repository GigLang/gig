# Gig Release & Packaging Infrastructure

This document describes how Gig releases (`v0.2.0` and newer) and system packages are built locally and automatically via GitHub Actions (`.github/workflows/release.yml`).

---

## 1. Dedicated Release Output Directory

All release binaries, OS installer packages, package-manager manifests, release notes, and SHA-256 checksums are staged in:

```text
release/v<version>/    (e.g. release/v0.2.0/)
```

`/release/` is gitignored so binary artifacts never bloat the Git repository while keeping every file in one directory ready for direct upload:

```sh
# Build everything (6 OS/CPU archives + all 8 package formats + SHA256SUMS):
sh ci/release.sh

# Upload everything to GitHub Releases:
gh release create v0.2.0 release/v0.2.0/* --notes-file release/v0.2.0/RELEASE_NOTES.md
```

---

## 2. Target Release Scripts (`ci/*-release.*`)

Each target script in `ci/` builds a stripped `ReleaseFast` flat distribution (`gig`, standard library `lib/`, `LICENSE`, `README.md`, plus the pure-Gig self-hosted `gigc` compiler on `x86_64-linux`) and writes `.tar.xz` / `.zip` + `.sha256` into `release/v<version>/`:

| Script | Artifact | Contents |
|---|---|---|
| `ci/x86_64-linux-release.sh` | `gig-x86_64-linux-<ver>.tar.xz` | Static `gig`, static `gigc`, `lib/`, `LICENSE`, `README.md` |
| `ci/aarch64-linux-release.sh` | `gig-aarch64-linux-<ver>.tar.xz` | Static `gig`, `lib/`, `LICENSE`, `README.md` |
| `ci/aarch64-macos-release.sh` | `gig-aarch64-macos-<ver>.tar.xz` | Apple Silicon `gig`, `lib/`, `LICENSE`, `README.md` |
| `ci/x86_64-macos-release.sh` | `gig-x86_64-macos-<ver>.tar.xz` | Intel macOS `gig`, `lib/`, `LICENSE`, `README.md` |
| `ci/x86_64-windows-release.sh` / `.ps1` | `gig-x86_64-windows-<ver>.zip` | `gig.exe`, `lib/`, `LICENSE`, `README.md` |
| `ci/aarch64-windows-release.sh` / `.ps1` | `gig-aarch64-windows-<ver>.zip` | `gig.exe`, `lib/`, `LICENSE`, `README.md` |

Both `gig` and `gigc` (`src/main.gig`) automatically locate the standard library relative to their own executable path across both flat archive layouts (`<prefix>/lib/std/std.gig`) and POSIX FHS package layouts (`<prefix>/lib/gig/std/std.gig`).

---

## 3. Supported Package Ecosystems (`packaging/`)

Run all package builders at once via `sh packaging/build-packages.sh`, or individually:

### 3.1 Debian / Ubuntu (`packaging/debian/`)
- **Infrastructure:** `control`, `rules`, `changelog`, `copyright`, `source/format`, and `build-deb.sh`.
- **Artifacts:** `gig_<ver>-1_amd64.deb`, `gig_<ver>-1_arm64.deb`.
- **Install layout:** `/usr/bin/gig` (plus `/usr/bin/gigc` on `amd64`), `/usr/lib/gig/`, `/usr/share/man/man1/gig.1.gz`, `/usr/share/doc/gig/`.

### 3.2 Canonical Snap (`packaging/snap/`)
- **Infrastructure:** `snapcraft.yaml` (`base: bare`, `confinement: classic`, `amd64` + `arm64`) and `build-snap.sh` (SquashFS `.snap` builder).
- **Artifacts:** `gig_<ver>_amd64.snap`, `gig_<ver>_arm64.snap`.

### 3.3 Flatpak (`packaging/flatpak/`)
- **Infrastructure:** Flathub manifest `org.giglang.Gig.yml` (`org.freedesktop.Sdk//24.08`), AppStream metadata `org.giglang.Gig.metainfo.xml`, `org.giglang.Gig.desktop`, and single-file bundle builder `build-flatpak.sh`.
- **Artifacts:** `gig-<ver>-x86_64.flatpak`, `gig-<ver>-aarch64.flatpak`, and SHA256-stamped `org.giglang.Gig.yml`.

### 3.4 Red Hat / Fedora / RHEL (`packaging/redhat/`)
- **Infrastructure:** `gig.spec` and `build-rpm.sh` (`rpmbuild -bb`).
- **Artifacts:** `gig-<ver>-1.x86_64.rpm`, `gig-<ver>-1.aarch64.rpm`.

### 3.5 Windows MSI Installer (`packaging/windows/msi/`)
- **Infrastructure:**
  - `gig-wix4.wxs` + `build-msi.ps1` for native Windows CI (WiX Toolset v4/v5).
  - `generate-wixl.py` + `build-msi.sh` for cross-platform `.msi` builds via `wixl` (`msitools`).
- **Behavior:** Installs to `C:\Program Files\Gig\` (`bin\gig.exe` and `lib\gig\`), registers `C:\Program Files\Gig\bin` in the system `PATH`, and uses stable `UpgradeCode` `{8F6C2B40-5D91-4E2A-9B37-1A4E8C02D9F1}` for clean major upgrades.
- **Artifacts:** `gig-<ver>-x86_64.msi`, `gig-<ver>-arm64.msi`.

### 3.6 Windows Package Manager — WinGet (`packaging/winget/`)
- **Why WinGet:** **WinGet** (`winget install GigLang.Gig`) is Microsoft's official default package manager pre-installed on all modern Windows 10 and Windows 11 systems, making it the most widely available and standard Windows package manager.
- **Infrastructure:** `generate-manifests.sh` extracts exact MSI `ProductCode` GUIDs and SHA-256 digests to emit schema `1.9.0` multi-file manifests under `packaging/winget/manifests/g/GigLang/Gig/<ver>/` and copies `GigLang.Gig.yaml`, `GigLang.Gig.installer.yaml`, and `GigLang.Gig.locale.en-US.yaml` to `release/v<ver>/`.

### 3.7 macOS Installer — `.pkg` vs `.dmg` (`packaging/macos/`)
- **Why `.pkg` is better than `.dmg` for Gig:**
  1. **CLI & FHS Layout:** `.dmg` disk images are designed for drag-and-drop GUI `.app` bundles installed into `/Applications`. Gig is a command-line compiler toolchain (`gig` executable + `lib/gig/` standard library + manpages) that belongs in `/usr/local/bin` and `/usr/local/lib/gig`.
  2. **Automatic `PATH` Registration:** `.pkg` writes `/etc/paths.d/gig` (and runs `postinstall`), making `gig` immediately available in new macOS Terminal sessions without manual `.zshrc` edits.
  3. **Headless, SSH, CI & MDM Support:** `sudo installer -pkg gig-0.2.0-aarch64-macos.pkg -target /` installs non-interactively in scripts, SSH sessions, and enterprise MDM (Jamf/Munki), matching how Rust, Go, Python, and Node.js distribute official macOS installers.
  4. **Receipt Tracking & Notarization:** `.pkg` registers `org.giglang.pkg.gig` with `pkgutil` and supports Developer ID Installer signing (`productsign`) and Apple notarization (`xcrun notarytool`).
- **Infrastructure:** `Distribution.xml.in`, `welcome.html.in`, `conclusion.html.in`, `scripts/postinstall`, `mkflatpkg.py`, and `build-pkg.sh` (uses native `pkgbuild` + `productbuild` on macOS, or `mkflatpkg.py` + `xar` when cross-building on Linux).
- **Artifacts:** `gig-<ver>-aarch64-macos.pkg`, `gig-<ver>-x86_64-macos.pkg`.

### 3.8 macOS & Linux Homebrew (`packaging/homebrew/`)
- **Infrastructure:** `gig.rb.in` and `generate-formula.sh`.
- **Artifacts:** Generates `packaging/homebrew/Formula/gig.rb` and `release/v<ver>/gig.rb` covering Apple Silicon macOS, Intel macOS, Linux ARM64, and Linux x86_64 with verified SHA-256 checksums and an end-to-end compilation `test do` block.

---

## 4. Automated GitHub Actions Release Workflow

Pushing a version tag (`git tag v0.2.0 && git push origin v0.2.0`) or triggering `.github/workflows/release.yml` via `workflow_dispatch` automatically:
1. Bootstraps `gig` from C11 shards via CMake and runs the CTest verification suite (`ctest --test-dir build`).
2. Builds all 6 target archives (`x86_64-linux`, `aarch64-linux`, `aarch64-macos`, `x86_64-macos`, `x86_64-windows`, `aarch64-windows`).
3. Builds `.deb`, `.rpm`, `.snap`, and `.flatpak` packages on Linux, native `.pkg` installers on `macos-15`, and native WiX v5 `.msi` installers on `windows-2022`.
4. Generates SHA-256-verified Homebrew (`gig.rb`), WinGet (`GigLang.Gig*.yaml`), and Flathub (`org.giglang.Gig.yml`) manifests plus `SHA256SUMS`.
5. Publishes all artifacts to GitHub Releases and (when optional repository secrets `SNAPCRAFT_STORE_CREDENTIALS`, `HOMEBREW_TAP_TOKEN`, `WINGET_TOKEN` are set) pushes updates directly to Snap Store, `GigLang/homebrew-tap`, and `microsoft/winget-pkgs`.
