#!/usr/bin/env python3
"""Cross-platform builder for macOS flat .pkg components (Payload, Scripts, Bom, PackageInfo).

Used on Linux cross-build hosts when Apple's native pkgbuild/productbuild are unavailable;
on macOS hosts, packaging/macos/build-pkg.sh invokes native pkgbuild + productbuild directly.
"""

import gzip
import io
import os
import stat
import struct
import sys
import zlib
from xml.sax.saxutils import escape


def write_odc_cpio_gz(root_dir: str, out_gz_path: str) -> tuple[int, int]:
    """Write a deterministic POSIX.1 'odc' (070707) gzipped cpio archive with 0:0 ownership."""
    entries: list[tuple[str, str]] = [(".", root_dir)]
    for dirpath, dirnames, filenames in os.walk(root_dir):
        dirnames.sort()
        filenames.sort()
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            rel = "./" + os.path.relpath(full, root_dir).replace(os.sep, "/")
            entries.append((rel, full))

    total_bytes = 0
    buf = io.BytesIO()
    ino = 1
    for rel, full in entries:
        st = os.lstat(full)
        is_dir = stat.S_ISDIR(st.st_mode)
        is_link = stat.S_ISLNK(st.st_mode)
        if is_dir:
            mode = 0o040755
            body = b""
            nlink = 2
        elif is_link:
            mode = 0o120777
            body = os.readlink(full).encode("utf-8")
            nlink = 1
        else:
            perm = 0o755 if (st.st_mode & 0o111) else 0o644
            mode = 0o100000 | perm
            with open(full, "rb") as f:
                body = f.read()
            nlink = 1
            total_bytes += len(body)

        name_bytes = rel.encode("utf-8") + b"\x00"
        header = (
            f"070707"
            f"{0:06o}"
            f"{ino & 0o777777:06o}"
            f"{mode:06o}"
            f"{0:06o}"
            f"{0:06o}"
            f"{nlink:06o}"
            f"{0:06o}"
            f"{0:011o}"
            f"{len(name_bytes):06o}"
            f"{len(body):011o}"
        ).encode("ascii")
        buf.write(header)
        buf.write(name_bytes)
        buf.write(body)
        ino += 1

    trailer_name = b"TRAILER!!!\x00"
    trailer_hdr = (
        f"070707{0:06o}{0:06o}{0:06o}{0:06o}{0:06o}{1:06o}{0:06o}{0:011o}"
        f"{len(trailer_name):06o}{0:011o}"
    ).encode("ascii")
    buf.write(trailer_hdr)
    buf.write(trailer_name)
    rem = buf.tell() % 512
    if rem:
        buf.write(b"\x00" * (512 - rem))

    with open(out_gz_path, "wb") as raw_f:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_f, compresslevel=9, mtime=0) as gz:
            gz.write(buf.getvalue())

    install_kb = max(1, (total_bytes + 1023) // 1024)
    return len(entries), install_kb


class BomBuilder:
    """Minimal Apple BOMStore v1 generator recording the package's Paths B-tree."""

    def __init__(self) -> None:
        self.blocks: list[bytes | None] = [None]  # index 0 is reserved null block

    def add_block(self, data: bytes) -> int:
        idx = len(self.blocks)
        self.blocks.append(data)
        return idx

    def build_paths_tree(self, root_dir: str) -> int:
        nodes: list[tuple[int, str, str]] = [(0, ".", root_dir)]
        id_by_rel: dict[str, int] = {".": 1}
        next_id = 2
        for dirpath, dirnames, filenames in os.walk(root_dir):
            dirnames.sort()
            filenames.sort()
            parent_rel = "." if dirpath == root_dir else "./" + os.path.relpath(dirpath, root_dir).replace(os.sep, "/")
            parent_id = id_by_rel[parent_rel]
            for dname in dirnames:
                full = os.path.join(dirpath, dname)
                rel = f"{parent_rel}/{dname}"
                id_by_rel[rel] = next_id
                nodes.append((parent_id, dname, full))
                next_id += 1
            for fname in filenames:
                full = os.path.join(dirpath, fname)
                rel = f"{parent_rel}/{fname}"
                id_by_rel[rel] = next_id
                nodes.append((parent_id, fname, full))
                next_id += 1

        kv_pairs: list[tuple[int, int]] = []
        for path_id, (parent_id, basename, full) in enumerate(nodes, start=1):
            st = os.lstat(full)
            if stat.S_ISDIR(st.st_mode):
                bom_type = 2
                mode = 0o040755
                size = 0
                cksum = 0
                link_bytes = b""
            elif stat.S_ISLNK(st.st_mode):
                bom_type = 3
                mode = 0o120777
                target = os.readlink(full).encode("utf-8") + b"\x00"
                size = len(target) - 1
                cksum = zlib.crc32(target) & 0xFFFFFFFF
                link_bytes = target
            else:
                bom_type = 1
                perm = 0o755 if (st.st_mode & 0o111) else 0o644
                mode = 0o100000 | perm
                with open(full, "rb") as f:
                    data = f.read()
                size = len(data)
                cksum = zlib.crc32(data) & 0xFFFFFFFF
                link_bytes = b""

            info2 = struct.pack(
                ">BBHIIIIIBIII",
                bom_type,
                1,
                0,
                mode,
                0,
                0,
                0,
                size,
                1,
                cksum,
                len(link_bytes),
                0,
            ) + link_bytes
            info2_idx = self.add_block(info2)
            info1 = struct.pack(">II", path_id, info2_idx)
            val_idx = self.add_block(info1)
            key = struct.pack(">I", parent_id) + basename.encode("utf-8") + b"\x00"
            key_idx = self.add_block(key)
            kv_pairs.append((key_idx, val_idx))

        # Split into leaf pages of up to 128 entries for valid B-tree block sizes
        leaf_indices: list[tuple[int, int]] = []  # (first_key_idx, leaf_block_idx)
        chunk_size = 128
        for i in range(0, len(kv_pairs), chunk_size):
            chunk = kv_pairs[i : i + chunk_size]
            leaf_Indices_placeholder = chunk
            leaf_indices.append((leaf_Indices_placeholder[0][0], i))

        # Allocate leaf block indices consecutively so forward/backward pointers are exact
        first_leaf_block = len(self.blocks)
        num_leaves = len(leaf_indices)
        for idx_i, i in enumerate(range(0, len(kv_pairs), chunk_size)):
            chunk = kv_pairs[i : i + chunk_size]
            fwd = (first_leaf_block + idx_i + 1) if (idx_i + 1 < num_leaves) else 0
            bwd = (first_leaf_block + idx_i - 1) if (idx_i > 0) else 0
            leaf_buf = bytearray(struct.pack(">HIIH", 1, fwd, bwd, len(chunk)))
            for k_idx, v_idx in chunk:
                leaf_buf.extend(struct.pack(">II", v_idx, k_idx))
            self.add_block(bytes(leaf_buf))

        if num_leaves == 1:
            root_idx = first_leaf_block
        else:
            root_buf = bytearray(struct.pack(">HIIH", 0, 0, 0, num_leaves))
            for idx_i, (first_k_idx, _) in enumerate(leaf_indices):
                child_block = first_leaf_block + idx_i
                root_buf.extend(struct.pack(">II", child_block, first_k_idx))
            root_idx = self.add_block(bytes(root_buf))

        tree_header = struct.pack(
            ">4sIIIIB",
            b"tree",
            1,
            root_idx,
            4096,
            len(kv_pairs),
            0,
        )
        return self.add_block(tree_header)

    def write(self, out_path: str) -> None:
        data_offset = 512
        block_ptrs: list[tuple[int, int]] = [(0, 0)]
        payload = bytearray()
        for blk in self.blocks[1:]:
            assert blk is not None
            addr = data_offset + len(payload)
            payload.extend(blk)
            block_ptrs.append((addr, len(blk)))

        index_offset = data_offset + len(payload)
        index_buf = bytearray(struct.pack(">I", len(block_ptrs)))
        for addr, length in block_ptrs:
            index_buf.extend(struct.pack(">II", addr, length))
        # Free list (2 empty entries)
        index_buf.extend(struct.pack(">I", 0))
        index_buf.extend(struct.pack(">IIII", 0, 0, 0, 0))
        index_len = len(index_buf)

        vars_offset = index_offset + index_len
        vars_buf = bytearray(struct.pack(">I", self._vars_list_len()))
        for name, blk_idx in self._vars_list:
            nb = name.encode("ascii")
            vars_buf.extend(struct.pack(">IB", blk_idx, len(nb)) + nb)
        vars_len = len(vars_buf)

        header = bytearray(512)
        struct.pack_into(
            ">8sIIIIII",
            header,
            0,
            b"BOMStore",
            1,
            len(block_ptrs) - 1,
            index_offset,
            index_len,
            vars_offset,
            vars_len,
        )

        with open(out_path, "wb") as f:
            f.write(header)
            f.write(payload)
            f.write(index_buf)
            f.write(vars_buf)

    def set_vars(self, vars_list: list[tuple[str, int]]) -> None:
        self._vars_list = vars_list

    def _vars_list_len(self) -> int:
        return len(self._vars_list)


def write_bom(root_dir: str, out_bom_path: str, file_count: int) -> None:
    bom = BomBuilder()
    bom_info_idx = bom.add_block(struct.pack(">IIII", 1, file_count, 1, 0))
    paths_idx = bom.build_paths_tree(root_dir)
    empty_leaf = bom.add_block(struct.pack(">HIIH", 1, 0, 0, 0))
    hl_tree = bom.add_block(struct.pack(">4sIIIIB", b"tree", 1, empty_leaf, 4096, 0, 0))
    vindex_leaf = bom.add_block(struct.pack(">HIIH", 1, 0, 0, 0))
    v_tree = bom.add_block(struct.pack(">4sIIIIB", b"tree", 1, vindex_leaf, 4096, 0, 0))
    vindex = bom.add_block(struct.pack(">IIB", 1, v_tree, 0))
    bom.set_vars([
        ("BomInfo", bom_info_idx),
        ("Paths", paths_idx),
        ("HLIndex", hl_tree),
        ("VIndex", vindex),
    ])
    bom.write(out_bom_path)


def main() -> int:
    if len(sys.argv) != 7:
        print(
            "usage: mkflatpkg.py <payload_root> <scripts_dir> <dist_tpl> <version> <host_arch> <work_pkg_dir>",
            file=sys.stderr,
        )
        return 1

    payload_root, scripts_dir, dist_tpl, version, host_arch, work_dir = sys.argv[1:]
    comp_dir = os.path.join(work_dir, "gig-component.pkg")
    os.makedirs(comp_dir, exist_ok=True)

    num_files, install_kb = write_odc_cpio_gz(payload_root, os.path.join(comp_dir, "Payload"))
    write_odc_cpio_gz(scripts_dir, os.path.join(comp_dir, "Scripts"))
    write_bom(payload_root, os.path.join(comp_dir, "Bom"), num_files)

    pkg_info = f"""<?xml version="1.0" encoding="utf-8"?>
<pkg-info overwrite-permissions="true" relocatable="false" identifier="org.giglang.pkg.gig" postinstall-action="none" version="{escape(version)}" format-version="2" generator-version="InstallCmds-831" install-location="/" auth="root">
    <payload numberOfFiles="{num_files}" installKBytes="{install_kb}"/>
    <bundle-version/>
    <upgrade-bundle/>
    <update-bundle/>
    <atomic-update-bundle/>
    <strict-identifier/>
    <relocate/>
    <scripts>
        <postinstall file="./postinstall"/>
    </scripts>
</pkg-info>
"""
    with open(os.path.join(comp_dir, "PackageInfo"), "w", encoding="utf-8") as f:
        f.write(pkg_info)

    with open(dist_tpl, "r", encoding="utf-8") as f:
        dist_xml = (
            f.read()
            .replace("@VERSION@", escape(version))
            .replace("@HOST_ARCH@", escape(host_arch))
            .replace("@INSTALL_KB@", str(install_kb))
        )
    with open(os.path.join(work_dir, "Distribution"), "w", encoding="utf-8") as f:
        f.write(dist_xml)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
