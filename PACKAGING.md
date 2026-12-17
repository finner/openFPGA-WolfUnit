# Packaging the Wolf Unit core for Analogue Pocket

Core `EmDav.WolfUnit`, platform `wolfunit`. The package is generated: edit
`src/tools/gen_pocket_package.py`, not the files under `dist/`.

## Build a release

1. Compile `src/fpga/ap_core.qpf` in Quartus Prime Lite (Cyclone V). It writes
   `src/fpga/output_files/ap_core.rbf` (`GENERATE_RBF_FILE ON` is in the .qsf).
2. Regenerate the package and add the bitstream:

       python3 src/tools/gen_pocket_package.py dist
       python3 src/tools/reverse_rbf.py            # ap_core.rbf -> dist/Cores/EmDav.WolfUnit/bitstream.rbf_r
       python3 src/tools/validate_pocket_json.py dist

   `reverse_rbf.py` prints the SHA-256 of the input and output. If the hash has
   not changed since the last build, that build changed nothing.
3. Zip the contents of `dist/` (not the folder itself) as
   `EmDav.WolfUnit_0.1.0_2026-12-04.zip`. Users extract it at the SD-card root.

## SD-card layout

    Cores/EmDav.WolfUnit/      core/data/video/audio/input/interact/variants .json,
                                    bitstream.rbf_r, icon.bin, info.txt, LICENSE
    Platforms/wolfunit.json, Platforms/_images/wolfunit.bin
    Assets/wolfunit/common/         README.txt; users put <setname>.rom here
    Assets/wolfunit/EmDav.WolfUnit/<Game name>.json      one instance per game (26)
    Presets/EmDav.WolfUnit/Interact/wolfunit/EmDav.WolfUnit/<Game name>.json   DIP switches per game
    Presets/EmDav.WolfUnit/Input/wolfunit/EmDav.WolfUnit/<Game name>.json      button labels per game
    Saves/wolfunit/EmDav.WolfUnit/<setname>.sav           created by the Pocket (CMOS)

When you copy files onto the card by hand, delete the five catalog caches in
`/System/` (`core_viewby_platform.bin`, `corelist_cache.bin`, `cores_cache.bin`,
`platform_viewby_category.bin`, `platforms_cache.bin`) or the core may not show up.

## Interfaces the RTL must match

### Data slots (data.json)

| pos | id | name | bridge address | size | parameters |
|---|---|---|---|---|---|
| 0 | 0 | Arcade Game (instance JSON) | - | - | 0x113 |
| 1 | 1 | Game ROM `<setname>.rom`, Assets/wolfunit/common | 0x00000000 | max 0x02A00000 | 0x108 (read-only) |
| 2 | 2 | CMOS `<setname>.sav`, nonvolatile | 0x40000000 | max 0xC000 (49152) | 0x22 (core-specific, 0xFF-fill when missing) |

- Slot limit 0x2A00000 so Mortal Kombat Trilogy (one 42 MB file) fits. Stock
  MK3/UMK3 images must still end before main RAM at 0x1F80000. Trilogy graphics
  start at file offset 0xA00000 and the loader stores them at SDRAM 0x2000000.
- Save: the core must write `0xC000` into datatable word **5** (slot position 2:
  word 2*2+1) after boot, otherwise the Pocket never creates the first save
  file (KB-001, KB-255). With no file the Pocket sends 0xC000 bytes of 0xFF.
- `size_exact` is left out on purpose: a save of the wrong size would stop the
  core with "size bad" (KB-254).

### Per-game configuration block 0x10000000 (instance `memory_writes`)

Draft from the MiSTer top and the MRAs (agent 1 to confirm):

| address | bits | meaning | UMK3 rev 1.2 |
|---|---|---|---|
| 0x10000000 | 31:0 | gfx_slots[31:0] (MRA config bytes 4,3,2,1) | 0x03020100 |
| 0x10000004 | 31:0 | gfx_slots[63:32] (bytes 8,7,6,5) | 0xFFFF04FF |
| 0x10000008 | 11:0 | year (security PIC) | 1994 |
| 0x1000000C | 0 / 1 / 2 / 3 | io_remap (WWF) / pal_ring (UMK3) / plus / trilogy wide | 0x2 |
| 0x10000010 | 11:0 | prog_base, 8 KB units (0 = original program) | 0 |
| 0x10000014 | 15:0 | default DIP word (MAME default) | 0xFD7D |
| 0x10000018 | 2:0 | game id: 0 MK3, 1 UMK3, 2 WWF, 3 Open Ice, 4 Hangtime, 5 Rampage | 1 |

Defaults: MK3/UMK3 0xFD7D, WWF 0x7FFD, Hangtimes 0x7F7D, Open Ice 0xEBBE, Rampage 0xFBBE.

### Interact registers 0x20000000 (draft; agent 4 to confirm)

| address | bits | element | notes |
|---|---|---|---|
| 0x20000000 | 0 | Reset Game (action, writes 1) | core makes a reset pulse; writeonly |
| 0x20000004 | 0 | Service Menu (check) | test button held while 1; read back |
| 0x20000008 | 0 | Service Credit (action, writes 1) | hold service coin ~8 frames; writeonly |
| 0x2000000C | 0 | Tilt (action) | reserved, no menu entry |
| 0x20000010 | 1:0 | Screen Shape (list 0/1/2) | scaler slot for the end-of-line word (agent 3) |
| 0x20000014 | 0 | Pause in Menu (check, default 1) | pause board while `osnotify_inmenu` |
| 0x20000020-0x2000003C | 15:0 | DIP XOR words 0-7 (lists) | DSW = cfg[0x10000014] ^ X0 ^ ... ^ X7 |

Every non-action register must read back what was written (the Pocket reads
each element every frame). An all-zero DIP XOR block gives MAME's defaults, so
the core needs no per-game DIP knowledge; the per-game presets hold the option
values (each is `(default field ^ setting) << shift`).

### Video (video.json)

400 x 254 active pixels (MAME midwunit visible area), 54.7 Hz. Scaler slots:
0 = 4:3 (arcade monitor), 1 = 160:127 (handheld 4x by 5x), 2 = 200:127 (square
pixels, 4x). Display modes: CRT Trinitron, reflective and backlit colour LCD.

### Buttons (input.json + presets)

| Pocket | MK3 / UMK3 | WWF | Open Ice / Hangtime | Rampage |
|---|---|---|---|---|
| Y | High Punch (B1) | Punch (B1) | - | Punch (B2) |
| B | Low Punch (B2) | Kick (B4) | Shoot / Block (B2) | Jump (B1) |
| X | High Kick (B3) | Power Punch (B3) | - | Kick (B3) |
| A | Low Kick (B4) | Power Kick (B5) | Pass / Steal (B3) | - |
| R | Block (B5) | Defense (B2) | Turbo (B1) | - |
| L | Run (B6) | - | - | - |
| Start | Start | Start | Start | Start |
| Select | Coin | Coin | Coin | Coin |

B1-B6 are the MiSTer core's button numbers (`<buttons>` order in the MRAs);
MAME port bits per layout are in the MiSTer top's "Inputs" section. MK layout:
IN0 bit 4 HP, 5 Block, 6 HK (P2 +8); IN1 bit 0 LP, 1 LK, 2 Run (P2 +4);
IN2 bit 0/1 coin 1/2, 2 start 1, 3 tilt, 4 test, 5 start 2, 6 service.
