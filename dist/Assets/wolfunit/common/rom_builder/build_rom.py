#!/usr/bin/env python3
# ============================================================================
#  build_rom.py - the Analogue Pocket ROM file for a Midway Wolf Unit game
#
#  Builds, from a MiSTer MRA (Gm0rk's Arcade-Midway-Wolf-Unit MRAs) and the
#  game's MAME ROMs, the file the Pocket core loads into data slot 1 at
#  bridge address 0. It is the MRA's ROM index 0 image byte for byte (what
#  MiSTer sends the core): the program ROM at 0, the DCS sound ROMs at
#  0x100000, the security PIC at 0x500000, the graphics at 0x502000 and, on
#  UMK3, the patched program copy after them. Mortal Kombat Trilogy
#  (setname mk3trlgy) is different: program 2 MB, sound 8 MB at 0x200000,
#  graphics 32 MB at 0xA00000, no PIC. The core relocates that graphics
#  region to SDRAM 0x2000000 when FLAGS[3] is set. The core writes byte
#  2n+1 / 2n of the file as the SDRAM word at byte address 2n, like MiSTer.
#
#  It also decodes the MRA's ROM index 1 (game id, graphics slots, patched
#  copy, attract sound units, ...) into the core's configuration registers
#  at bridge 0x10000000 (src/fpga/core/rom_cfg.sv) and can write them as the
#  instance JSON's "memory_writes" (--json).
#
#  Usage:
#    python build_rom.py "Ultimate Mortal Kombat 3 (rev 1.2).mra" umk3.zip -o umk3.rom
#    python build_rom.py GAME.mra ROMS [ROMS ...] -o GAME.rom [--json GAME_writes.json]
#  ROMS: MAME zips (merged or split: give the parent zip too) and/or folders
#  (searched recursively for files and zips). Files are matched by CRC32,
#  then by name. Python 3.6+, standard library only.
#
#  Copyright (C) 2026 - GPL-3.0-or-later (MRA format and layout by Gm0rk)
# ============================================================================

import argparse
import hashlib
import json
import os
import sys
import xml.etree.ElementTree as ET
import zipfile
import zlib

RAM_BASE = 0x1F80000          # main RAM (top 512 KB of the low 32 MB): a stock ROM file must end before it
# Mortal Kombat Trilogy: program 2 MB, sound 8 MB, then 32 MB of graphics.
# The loader stores graphics at SDRAM 0x2000000, so the file may pass RAM_BASE.
WIDE_GFX = 0xA00000
WIDE_MAX = 0x2A00000
CFG_BASE = 0x10000000

# MRA game ids (rom index 1, byte 0) as the MiSTer top level knows them
GAMES = {
    0: ("Mortal Kombat 3", 1994, 0, 0xFD7D),
    1: ("Ultimate Mortal Kombat 3", 1994, 0, 0xFD7D),
    2: ("WWF WrestleMania", 1995, 1, 0x7FFD),
    3: ("2 On 2 Open Ice Challenge", 1995, 2, 0xEBBE),
    4: ("NBA Hangtime / Maximum Hangtime", 1996, 2, 0x7F7D),
    5: ("Rampage World Tour", 1997, 3, 0xFBBE),
}   # id: (name, year for the security PIC, control layout 0 MK 1 WWF 2 4P 3 3P, MAME default DSW)
G_MK3, G_UMK3, G_WWF, G_OPENICE, G_NBAHANGT = 0, 1, 2, 3, 4


def die(msg):
    sys.stderr.write("build_rom: error: " + msg + "\n")
    sys.exit(1)


# ---------------------------------------------------------------------------- ROM sources
class RomSource:
    """ROM files by CRC32 and by name from zips and folders."""

    def __init__(self, paths):
        self.by_crc = {}
        self.by_name = {}
        for p in paths:
            if os.path.isdir(p):
                for root, dirs, files in os.walk(p):
                    dirs.sort()
                    for f in sorted(files):
                        self._add(os.path.join(root, f))
            elif os.path.isfile(p):
                self._add(p)
            else:
                die("not found: " + p)

    def _add(self, path):
        if path.lower().endswith(".zip"):
            try:
                z = zipfile.ZipFile(path)
            except zipfile.BadZipFile:
                die("bad zip: " + path)
            with z:
                for info in z.infolist():
                    if info.is_dir() if hasattr(info, "is_dir") else info.filename.endswith("/"):
                        continue
                    ref = ("zip", path, info.filename)
                    self.by_crc.setdefault("%08x" % info.CRC, ref)
                    self.by_name.setdefault(os.path.basename(info.filename).lower(), ref)
        else:
            if os.path.getsize(path) > 64 * 1024 * 1024:
                return
            with open(path, "rb") as f:
                crc = "%08x" % (zlib.crc32(f.read()) & 0xFFFFFFFF)
            ref = ("file", path, None)
            self.by_crc.setdefault(crc, ref)
            self.by_name.setdefault(os.path.basename(path).lower(), ref)

    @staticmethod
    def _read(ref):
        kind, path, member = ref
        if kind == "zip":
            with zipfile.ZipFile(path) as z:
                return z.read(member)
        with open(path, "rb") as f:
            return f.read()

    def get(self, crc, name):
        ref = None
        if crc:
            ref = self.by_crc.get(crc.lower().zfill(8))
        if ref is None and name and not crc:
            ref = self.by_name.get(os.path.basename(name).lower())
        if ref is None:
            die("ROM %s (crc %s) not found in the given zips / folders" % (name, crc))
        data = self._read(ref)
        if crc and "%08x" % (zlib.crc32(data) & 0xFFFFFFFF) != crc.lower().zfill(8):
            die("CRC mismatch for %s in %s" % (name, ref[1]))
        return data


# ---------------------------------------------------------------------------- MRA assembly
def num(s, default=None):
    if s is None:
        return default
    return int(s, 0)


def part_bytes(p, src, md5=None):
    if p.get("crc") or p.get("name"):
        d = src.get(p.get("crc"), p.get("name"))
        off = num(p.get("offset"), 0)
        ln = num(p.get("length"))
        d = d[off:] if ln is None else d[off:off + ln]
    else:
        d = bytes.fromhex("".join((p.text or "").split()))
    rep = num(p.get("repeat"))
    if rep is not None:
        d = d * rep
    if md5 is not None:
        md5.update(d)
    return d


def interleave(el, src, md5=None):
    """MRA <interleave output="16|32">: each part's map names, per output
    byte, which of its bytes goes there; the map's rightmost digit is the
    first byte of the output word ("01": the part's byte 1 to output byte 0)."""
    w = int(el.get("output")) // 8
    parts = []
    for p in el.findall("part"):
        m = (p.get("map") or "").strip()
        if len(m) != w:
            die("interleave map %r does not match output %s" % (m, el.get("output")))
        parts.append((part_bytes(p, src, md5), m[::-1]))     # m[::-1][k]: output byte k
    words = None
    for d, m in parts:
        k = max(int(c) for c in m)
        if k == 0 or len(d) % k:
            die("interleave part size %d does not fit map %r" % (len(d), m))
        n = len(d) // k
        if words is None:
            words = n
        elif n != words:
            die("interleave parts of different lengths")
    out = bytearray(words * w)
    for d, m in parts:
        k = max(int(c) for c in m)
        for pos, ch in enumerate(m):
            if ch != "0":
                out[pos::w] = d[int(ch) - 1::k]
    return bytes(out)


def build(mra_path, src):
    root = ET.parse(mra_path).getroot()
    roms = root.findall("rom")
    rom0 = next((r for r in roms if r.get("index", "0") == "0"), None)
    rom1 = next((r for r in roms if r.get("index") == "1"), None)
    if rom0 is None:
        die("the MRA has no <rom index=\"0\">")
    # Main_MiSTer's md5: every part's data in MRA order, before interleaving
    # and without the patches
    img = bytearray()
    md5 = hashlib.md5()
    for el in rom0:
        if el.tag == "part":
            img += part_bytes(el, src, md5)
        elif el.tag == "interleave":
            img += interleave(el, src, md5)
        elif el.tag == "patch":
            off = num(el.get("offset"))
            data = bytes.fromhex("".join((el.text or "").split()))
            if off + len(data) > len(img):
                die("patch at %#x past the end of the image" % off)
            img[off:off + len(data)] = data
    got = md5.hexdigest()
    want = (rom0.get("md5") or "").lower()
    if want and want != "none" and want != got:
        die("ROM md5 %s does not match the MRA's %s (wrong ROM versions?)" % (got, want))
    cfg = b""
    if rom1 is not None:
        for el in rom1:
            if el.tag == "part":
                cfg += part_bytes(el, src)
    name = (root.findtext("name") or os.path.basename(mra_path)).strip()
    setname = (root.findtext("setname") or "").strip()
    return name, setname, bytes(img), cfg, want, got


# ---------------------------------------------------------------------------- configuration
def config_regs(cfg, wide=False):
    """rom index 1 -> the 16 rom_cfg registers, decoded as the MiSTer top
    level does (Arcade-Midway-Wolf-Unit.sv, "Game configuration")."""
    c = bytearray(cfg[:42]) + bytearray(max(0, 42 - len(cfg)))
    if len(cfg) < 9:
        die("ROM index 1 has %d bytes; at least 9 (game id + graphics slots) are needed" % len(cfg))
    gid = c[0] & 7
    if gid not in GAMES:
        die("unknown game id %d in ROM index 1" % gid)
    _, year, layout, dsw = GAMES[gid]
    mk = gid in (G_MK3, G_UMK3)
    plus = gid == G_UMK3 and bool(c[15] & 8)
    alt = c[10] | c[11] << 8
    if alt >> 12:
        die("patched program copy base %#x does not fit 12 bits" % alt)
    at_ok = gid in (G_MK3, G_UMK3, G_OPENICE)
    at_a0 = c[18] | c[19] << 8 | (c[20] & 7) << 16
    at_w0 = (c[21] | c[22] << 8) if at_ok else 0
    at_a1 = c[23] | c[24] << 8 | (c[25] & 7) << 16
    at_w1 = (c[26] | c[27] << 8) if at_ok else 0
    dif = [0, 0, 0, 0]
    if gid in (G_OPENICE, G_WWF, G_NBAHANGT):
        dif = [c[28 + 3 * i] | c[29 + 3 * i] << 8 | (c[30 + 3 * i] & 7) << 16 for i in range(4)]
    st = (c[28] | c[29] << 8 | (c[30] & 7) << 16) if mk else 0
    stage = (st | (c[30] >> 7) << 23 | (c[31] & 31) << 24) if mk else 0
    lvl = (c[16] | c[17] << 8) if mk else 0
    flags = (gid == G_WWF) | (gid == G_UMK3) << 1 | plus << 2 | (0x8 if wide else 0)
    game = gid | layout << 4
    regs = [c[1] | c[2] << 8 | c[3] << 16 | c[4] << 24,
            c[5] | c[6] << 8 | c[7] << 16 | c[8] << 24,
            year, flags, alt, dsw, game, at_a0, at_w0, at_a1, at_w1] + dif + [stage, lvl]
    names = ["GFX_LO", "GFX_HI", "YEAR", "FLAGS", "ALT", "DSW", "GAME", "AT_A0", "AT_W0", "AT_A1", "AT_W1",
             "DIF_A0", "DIF_A1", "DIF_A2", "DIF_A3", "STAGE", "LVL"]
    return gid, list(zip(names, regs))


def main():
    ap = argparse.ArgumentParser(description="Build the Analogue Pocket Wolf Unit ROM file from an MRA and MAME ROMs.")
    ap.add_argument("mra", help="the game's .mra file")
    ap.add_argument("roms", nargs="+", help="MAME zip(s) and/or folder(s) with the ROMs")
    ap.add_argument("-o", "--out", required=True, help="output ROM file (e.g. umk3.rom)")
    ap.add_argument("--json", help="also write the configuration registers as instance JSON memory_writes")
    args = ap.parse_args()

    src = RomSource(args.roms)
    name, setname, img, cfg, want, mra_md5 = build(args.mra, src)
    wide = setname == "mk3trlgy"
    if wide:
        if len(img) > WIDE_MAX:
            die("image is %#x bytes; a trilogy image must be %#x or smaller" % (len(img), WIDE_MAX))
        if len(img) < WIDE_GFX:
            die("trilogy image is %#x bytes; graphics are expected at %#x" % (len(img), WIDE_GFX))
    elif len(img) > RAM_BASE:
        die("image is %#x bytes; it must end before main RAM at %#x" % (len(img), RAM_BASE))
    pad = (-len(img)) % 4                  # bridge words are 32 bits
    out = img + bytes(pad)
    with open(args.out, "wb") as f:
        f.write(out)
    crc = "%08x" % (zlib.crc32(out) & 0xFFFFFFFF)
    md5 = hashlib.md5(out).hexdigest()
    print("%s" % name)
    print("  %s: %d bytes (%#x), crc32 %s, md5 %s" % (args.out, len(out), len(out), crc, md5))
    if want:
        print("  MRA md5 %s matches" % want)
    if wide:
        print("  trilogy layout: program 2 MB, sound 8 MB at %#x, graphics at file %#x -> SDRAM 0x2000000" % (0x200000, WIDE_GFX))

    if cfg:
        gid, regs = config_regs(cfg, wide)
        print("  game id %d (%s); configuration registers at %#x:" % (gid, GAMES[gid][0], CFG_BASE))
        for i, (n, v) in enumerate(regs):
            print("    %#010x %-7s %#010x" % (CFG_BASE + 4 * i, n, v))
        if args.json:
            writes = [{"address": "0x%08X" % (CFG_BASE + 4 * i), "data": "0x%08X" % v} for i, (n, v) in enumerate(regs)]
            with open(args.json, "w") as f:
                json.dump({"memory_writes": writes}, f, indent=4)
                f.write("\n")
            print("  memory_writes: %s" % args.json)
    else:
        print("  (the MRA has no ROM index 1: no configuration registers)")
        if args.json:
            die("--json: the MRA has no ROM index 1")


if __name__ == "__main__":
    main()
