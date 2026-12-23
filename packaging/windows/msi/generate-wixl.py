#!/usr/bin/env python3
"""Generate a deterministic WiX v3 / wixl .wxs installer manifest for a Gig Windows bundle."""

import hashlib
import os
import sys
import uuid
from xml.sax.saxutils import escape

UPGRADE_CODE = "8F6C2B40-5D91-4E2A-9B37-1A4E8C02D9F1"
NS_GUID = uuid.UUID("8f6c2b40-5d91-4e2a-9b37-1a4e8c02d9f1")


def det_guid(key: str) -> str:
    return "{" + str(uuid.uuid5(NS_GUID, key)).upper() + "}"


def det_id(prefix: str, key: str) -> str:
    digest = hashlib.sha1(key.encode("utf-8")).hexdigest()[:16].upper()
    return f"{prefix}_{digest}"


def main() -> int:
    if len(sys.argv) != 5:
        print(
            "usage: generate-wixl.py <bundle_dir> <version> <arch:x64|arm64> <out.wxs>",
            file=sys.stderr,
        )
        return 1

    bundle_dir = os.path.abspath(sys.argv[1])
    version = sys.argv[2]
    arch = sys.argv[3]
    out_wxs = sys.argv[4]

    if arch not in ("x64", "arm64"):
        print(f"error: unsupported MSI arch '{arch}'", file=sys.stderr)
        return 1

    product_code = det_guid(f"product:{version}:{arch}")
    package_dir_id = "ProgramFiles64Folder"
    is_win64 = "yes"

    lib_src_root = os.path.join(bundle_dir, "lib")
    if not os.path.isdir(lib_src_root):
        print(f"error: missing lib directory at {lib_src_root}", file=sys.stderr)
        return 1

    component_ids = ["Cmp_GigExe", "Cmp_License", "Cmp_Readme"]

    def emit_lib_tree(fs_dir: str, rel_prefix: str, indent: str, lines: list[str]) -> None:
        entries = sorted(os.listdir(fs_dir))
        files = [e for e in entries if os.path.isfile(os.path.join(fs_dir, e))]
        dirs = [e for e in entries if os.path.isdir(os.path.join(fs_dir, e))]

        for fname in files:
            rel_path = f"{rel_prefix}/{fname}" if rel_prefix else fname
            cmp_id = det_id("Cmp", f"{arch}:{rel_path}")
            fil_id = det_id("Fil", f"{arch}:{rel_path}")
            guid = det_guid(f"cmp:{version}:{arch}:{rel_path}")
            full_path = os.path.join(fs_dir, fname)
            component_ids.append(cmp_id)
            lines.append(
                f'{indent}<Component Id="{cmp_id}" Guid="{guid}" Win64="{is_win64}">'
            )
            lines.append(
                f'{indent}  <File Id="{fil_id}" Name="{escape(fname)}" '
                f'Source="{escape(full_path)}" KeyPath="yes" />'
            )
            lines.append(f"{indent}</Component>")

        for dname in dirs:
            rel_dir = f"{rel_prefix}/{dname}" if rel_prefix else dname
            dir_id = det_id("Dir", f"{arch}:{rel_dir}")
            lines.append(f'{indent}<Directory Id="{dir_id}" Name="{escape(dname)}">')
            emit_lib_tree(os.path.join(fs_dir, dname), rel_dir, indent + "  ", lines)
            lines.append(f"{indent}</Directory>")

    tree_lines: list[str] = []
    emit_lib_tree(lib_src_root, "", "              ", tree_lines)

    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">',
        f'  <Product Id="{product_code}"',
        '           Name="Gig Programming Language"',
        '           Language="1033"',
        f'           Version="{escape(version)}"',
        '           Manufacturer="Gig Contributors"',
        f'           UpgradeCode="{{{UPGRADE_CODE}}}">',
        '    <Package InstallerVersion="500"',
        '             Compressed="yes"',
        '             InstallScope="perMachine"',
        '             Description="Gig memory-safe runtime-less systems language toolchain"',
        '             Comments="https://gig-lang.org" />',
        '    <MajorUpgrade DowngradeErrorMessage="A newer version of Gig is already installed." />',
        '    <Media Id="1" Cabinet="gig.cab" EmbedCab="yes" />',
        '    <Property Id="ARPHELPLINK" Value="https://gig-lang.org" />',
        '    <Property Id="ARPURLINFOABOUT" Value="https://github.com/GigLang/gig" />',
        '    <Directory Id="TARGETDIR" Name="SourceDir">',
        f'      <Directory Id="{package_dir_id}">',
        '        <Directory Id="INSTALLDIR" Name="Gig">',
        f'          <Component Id="Cmp_License" Guid="{det_guid(f"license:{version}:{arch}")}" Win64="{is_win64}">',
        f'            <File Id="Fil_License" Name="LICENSE" Source="{escape(os.path.join(bundle_dir, "LICENSE"))}" KeyPath="yes" />',
        '          </Component>',
        f'          <Component Id="Cmp_Readme" Guid="{det_guid(f"readme:{version}:{arch}")}" Win64="{is_win64}">',
        f'            <File Id="Fil_Readme" Name="README.md" Source="{escape(os.path.join(bundle_dir, "README.md"))}" KeyPath="yes" />',
        '          </Component>',
        '          <Directory Id="BinDir" Name="bin">',
        f'            <Component Id="Cmp_GigExe" Guid="{det_guid(f"gigexe:{version}:{arch}")}" Win64="{is_win64}">',
        f'              <File Id="Fil_GigExe" Name="gig.exe" Source="{escape(os.path.join(bundle_dir, "gig.exe"))}" KeyPath="yes" />',
        '              <Environment Id="Env_Path" Name="PATH" Value="[BinDir]" Permanent="no" Part="last" Action="set" System="yes" />',
        '            </Component>',
        '          </Directory>',
        '          <Directory Id="LibParentDir" Name="lib">',
        '            <Directory Id="GigLibDir" Name="gig">',
        *tree_lines,
        '            </Directory>',
        '          </Directory>',
        '        </Directory>',
        '      </Directory>',
        '    </Directory>',
        '    <Feature Id="MainFeature" Title="Gig Compiler and Standard Library" Level="1">',
    ]
    for cid in component_ids:
        lines.append(f'      <ComponentRef Id="{cid}" />')
    lines.extend(
        [
            "    </Feature>",
            "  </Product>",
            "</Wix>",
            "",
        ]
    )

    os.makedirs(os.path.dirname(os.path.abspath(out_wxs)), exist_ok=True)
    with open(out_wxs, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
