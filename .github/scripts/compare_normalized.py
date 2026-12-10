#!/usr/bin/env python3
"""Normalized comparison gate for hazkey-community CI packages.

Compares two .pkg.tar.zst builds of the same commit (CI vs CI) and decides
whether they are equivalent up to known-benign nondeterminism:

  * Package metadata files (.PKGINFO, .BUILDINFO, .MTREE) are excluded.
  * Every other payload file must be byte-identical, except:
      - hazkey-community-server: the .note.gnu.build-id and .swift_modhash
        ELF sections are masked (zeroed) before comparison. The build-id is
        a content hash and .swift_modhash varies run to run even for
        identical input (diagnosed 2026-12-10); the code sections were
        byte-identical in the diagnosis.
      - hazkey-community-settings: the .note.gnu.build-id section is
        masked, and differing bytes are accepted only where they fall
        inside an 8-byte big-endian millisecond-epoch field that sits at
        offset +14 of a 22-byte Qt rcc resource-tree node (the node's
        name/flags/locale/data-offset fields must be identical on both
        sides and structurally sane). These fields carry the checkout-time
        mtimes that rcc embeds.

Exit status: 0 = PASS (equivalent), 1 = FAIL (unexpected differences),
2 = usage / processing error.
"""

import os
import struct
import subprocess
import sys
import tempfile

META_FILES = {".PKGINFO", ".BUILDINFO", ".MTREE"}
SERVER_BASENAME = "hazkey-community-server"
SETTINGS_BASENAME = "hazkey-community-settings"

# Plausible range for rcc last-modified values (ms since epoch):
TS_MIN = 946_684_800_000        # 2000-01-01T00:00:00Z
TS_MAX = 4_102_444_800_000      # 2100-01-01T00:00:00Z
MAX_RCC_WINDOWS = 64            # sanity bound on masked timestamp fields


# --------------------------------------------------------------------------
# ELF section table (minimal, read-only)
# --------------------------------------------------------------------------

def elf_sections(data):
    """Return {section_name: (file_offset, size)} for sections that occupy
    file bytes, or None if data is not a parseable ELF image."""
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return None
    ei_class = data[4]
    ei_data = data[5]
    if ei_data == 1:
        en = "<"
    elif ei_data == 2:
        en = ">"
    else:
        return None
    try:
        if ei_class == 2:  # ELF64
            (e_shoff,) = struct.unpack_from(en + "Q", data, 0x28)
            (e_shentsize,) = struct.unpack_from(en + "H", data, 0x3A)
            (e_shnum,) = struct.unpack_from(en + "H", data, 0x3C)
            (e_shstrndx,) = struct.unpack_from(en + "H", data, 0x3E)
            sh_fmt, sh_size_min = en + "IIQQQQIIQQ", 64
        elif ei_class == 1:  # ELF32
            (e_shoff,) = struct.unpack_from(en + "I", data, 0x20)
            (e_shentsize,) = struct.unpack_from(en + "H", data, 0x2E)
            (e_shnum,) = struct.unpack_from(en + "H", data, 0x30)
            (e_shstrndx,) = struct.unpack_from(en + "H", data, 0x32)
            sh_fmt, sh_size_min = en + "IIIIIIIIII", 40
        else:
            return None
    except struct.error:
        return None
    if e_shoff == 0 or e_shentsize < sh_size_min:
        return {}

    def read_shdr(idx):
        off = e_shoff + idx * e_shentsize
        vals = struct.unpack_from(sh_fmt, data, off)
        # (name, type, flags, addr, offset, size, link, ...)
        return {
            "name": vals[0], "type": vals[1], "offset": vals[4],
            "size": vals[5], "link": vals[6],
        }

    try:
        sh0 = read_shdr(0)
        if e_shnum == 0:
            e_shnum = sh0["size"]
        if e_shstrndx == 0xFFFF:  # SHN_XINDEX
            e_shstrndx = sh0["link"]
        if e_shnum == 0 or e_shstrndx >= e_shnum:
            return {}
        strhdr = read_shdr(e_shstrndx)
        strtab = data[strhdr["offset"]:strhdr["offset"] + strhdr["size"]]
        sections = {}
        for i in range(e_shnum):
            sh = read_shdr(i)
            if sh["type"] == 8:  # SHT_NOBITS: no file bytes
                continue
            noff = sh["name"]
            if noff >= len(strtab):
                continue
            end = strtab.find(b"\x00", noff)
            name = strtab[noff:end].decode("utf-8", "replace")
            if name:
                sections[name] = (sh["offset"], sh["size"])
        return sections
    except (struct.error, IndexError):
        return None


def mask_sections(data, names):
    """Zero the file ranges of the named sections. Returns (bytes, masked)."""
    secs = elf_sections(data)
    if secs is None:
        return data, []
    out = bytearray(data)
    masked = []
    for name in names:
        if name in secs:
            off, size = secs[name]
            if off + size <= len(out):
                out[off:off + size] = b"\x00" * size
                masked.append(name)
    return bytes(out), masked


# --------------------------------------------------------------------------
# Settings: Qt rcc timestamp masking
# --------------------------------------------------------------------------

def _be16(b, o):
    return struct.unpack_from(">H", b, o)[0]


def _be32(b, o):
    return struct.unpack_from(">I", b, o)[0]


def _be64(b, o):
    return struct.unpack_from(">Q", b, o)[0]


def _valid_rcc_window(a, b, w, rodata):
    """True if [w, w+8) is the last-modified field (node+14) of a 22-byte
    rcc tree node whose other fields are identical and sane in both files.
    Node layout: name_off(4) flags(2) country(2) language(2) data_off(4)
    last_modified(8, BE, ms since epoch)."""
    node = w - 14
    rod_off, rod_size = rodata
    if node < rod_off or w + 8 > rod_off + rod_size:
        return False
    if a[node:w] != b[node:w]:
        return False
    name_off = _be32(a, node)
    flags = _be16(a, node + 4)
    country = _be16(a, node + 6)
    language = _be16(a, node + 8)
    if name_off >= rod_size:
        return False
    if flags & ~0x07:  # Compressed|Directory|ZSTD
        return False
    if country > 0x0200 or language > 0x0200:
        return False
    for buf in (a, b):
        ts = _be64(buf, w)
        if not (TS_MIN <= ts <= TS_MAX):
            return False
    return True


def settings_differences(a, b):
    """Compare settings binaries with build-id masked. Returns
    (ok, n_ts_windows, detail). Differing bytes outside the build-id
    section must be fully covered by validated rcc timestamp windows."""
    a2, masked_a = mask_sections(a, [".note.gnu.build-id"])
    b2, _ = mask_sections(b, [".note.gnu.build-id"])
    if len(a2) != len(b2):
        return False, 0, "size mismatch after build-id mask"
    if a2 == b2:
        return True, 0, "identical after build-id mask"
    secs = elf_sections(a2)
    if not secs or ".rodata" not in secs:
        return False, 0, "no .rodata section to validate rcc fields against"
    rodata = secs[".rodata"]
    # collect contiguous differing runs
    runs = []
    start = None
    for i in range(len(a2)):
        if a2[i] != b2[i]:
            if start is None:
                start = i
        elif start is not None:
            runs.append((start, i))
            start = None
    if start is not None:
        runs.append((start, len(a2)))
    windows = []
    for (s, e) in runs:
        found = None
        for w in range(max(e - 8, 0), s + 1):
            if _valid_rcc_window(a2, b2, w, rodata):
                found = w
                break
        if found is None:
            return False, len(windows), (
                "unexplained differing bytes at %#x..%#x" % (s, e))
        if windows and found < windows[-1] + 8:
            return False, len(windows), (
                "overlapping rcc windows at %#x" % found)
        windows.append(found)
        if len(windows) > MAX_RCC_WINDOWS:
            return False, len(windows), "too many rcc timestamp windows"
    return True, len(windows), "rcc timestamps masked: %d" % len(windows)


# --------------------------------------------------------------------------
# Package handling
# --------------------------------------------------------------------------

def extract_package(pkg_path, dest):
    tar = "bsdtar" if _which("bsdtar") else "tar"
    r = subprocess.run([tar, "-xf", pkg_path, "-C", dest],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError("extract failed for %s: %s" % (pkg_path, r.stderr))


def _which(prog):
    for p in os.environ.get("PATH", "").split(os.pathsep):
        if os.path.isfile(os.path.join(p, prog)):
            return os.path.join(p, prog)
    return None


def collect_files(root):
    """Map relative path -> ('file', abspath) or ('link', target)."""
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root)
            if os.path.islink(full):
                out[rel] = ("link", os.readlink(full))
            elif os.path.isfile(full):
                out[rel] = ("file", full)
    return out


def compare_file(rel, pa, pb, notes):
    """Compare one payload file pair. Returns None if equivalent, else a
    human-readable difference description."""
    with open(pa, "rb") as f:
        a = f.read()
    with open(pb, "rb") as f:
        b = f.read()
    base = os.path.basename(rel)
    secs_a = elf_sections(a)
    if base == SERVER_BASENAME and secs_a and ".swift_modhash" in secs_a:
        # The real Swift server binary (usr/bin/hazkey-community-server is a
        # shell-script launcher with the same basename; it falls through to
        # the byte-exact comparison below).
        if len(a) != len(b):
            return "server size mismatch (%d vs %d)" % (len(a), len(b))
        a2, masked = mask_sections(a, [".note.gnu.build-id", ".swift_modhash"])
        b2, _ = mask_sections(b, [".note.gnu.build-id", ".swift_modhash"])
        if a2 != b2:
            return "server differs outside build-id/.swift_modhash masks"
        notes.append("%s: masked %s" % (rel, "+".join(masked)))
        return None
    if base == SETTINGS_BASENAME and secs_a is not None:
        ok, _n, detail = settings_differences(a, b)
        if not ok:
            return "settings: %s" % detail
        notes.append("%s: %s" % (rel, detail))
        return None
    if a != b:
        return "payload differs (byte-exact required)"
    return None


def main(argv):
    if len(argv) != 3:
        print("usage: compare_normalized.py PKG_A PKG_B", file=sys.stderr)
        return 2
    pkg_a, pkg_b = argv[1], argv[2]
    for p in (pkg_a, pkg_b):
        if not os.path.isfile(p):
            print("error: not a file: %s" % p, file=sys.stderr)
            return 2
    with tempfile.TemporaryDirectory(prefix="cmpnorm-") as td:
        da, db = os.path.join(td, "a"), os.path.join(td, "b")
        os.makedirs(da)
        os.makedirs(db)
        try:
            extract_package(pkg_a, da)
            extract_package(pkg_b, db)
        except RuntimeError as e:
            print("error: %s" % e, file=sys.stderr)
            return 2
        fa, fb = collect_files(da), collect_files(db)
        # strip package metadata at the root
        for coll in (fa, fb):
            for meta in list(coll):
                if meta in META_FILES:
                    del coll[meta]
        diffs = []
        notes = []
        all_rels = sorted(set(fa) | set(fb))
        for rel in all_rels:
            if rel not in fa:
                diffs.append("%s: only in %s" % (rel, pkg_b))
                continue
            if rel not in fb:
                diffs.append("%s: only in %s" % (rel, pkg_a))
                continue
            ka, kb = fa[rel], fb[rel]
            if ka[0] != kb[0]:
                diffs.append("%s: type mismatch (%s vs %s)"
                             % (rel, ka[0], kb[0]))
                continue
            if ka[0] == "link":
                if ka[1] != kb[1]:
                    diffs.append("%s: symlink target differs (%s vs %s)"
                                 % (rel, ka[1], kb[1]))
                continue
            d = compare_file(rel, ka[1], kb[1], notes)
            if d:
                diffs.append("%s: %s" % (rel, d))
        n_files = len(all_rels)
        if diffs:
            print("FAIL: %d unexpected difference(s) across %d payload entries"
                  % (len(diffs), n_files))
            for d in diffs:
                print("  " + d)
            return 1
        print("PASS: %d payload entries equivalent under normalized comparison"
              % n_files)
        for n in notes:
            print("  note: " + n)
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
