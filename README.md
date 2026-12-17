# Wolf Unit+ for Analogue Pocket

An openFPGA core for the Analogue Pocket. On the Pocket it appears as
**Wolf Unit+**. This is a Pocket port of
[Gm0rk's Midway Wolf Unit MiSTer core](https://github.com/Gm0rk/Arcade-Midway-Wolf-Unit_MiSTer).
The hardware it runs is Midway's Wolf Unit board: a TMS34010 at 50 MHz, the
DMA blitter, and DCS sound on an ADSP-2105.

The Pocket port itself is EmDav's
[openFPGA-MortalKombat3](https://github.com/emdavfpga-code/openFPGA-MortalKombat3).
This tree keeps that port and adds **Mortal Kombat Trilogy (USA)**, using the
wide ROM layout from
[strygo's wolfunit-mkt](https://github.com/strygo/wolfunit-mkt) (a fork of
[blahm1d's Wolf Unit core](https://github.com/blahm1d/MiSTer-cores)).

Packaged games, under Arcade > Wolf Unit+:

- Ultimate Mortal Kombat 3 (rev 1.2)
- Ultimate Mortal Kombat 3 Plus (Beta 2)
- Mortal Kombat 3 (rev 2.1)
- Mortal Kombat Trilogy (USA), from a `mk3trlgy.zip` you build with the
  Trilogy arcade-backport kit (not included)

Version 0.1.0. MK3 and UMK3 were tested on hardware by EmDav (full speed,
sound, saves, DIP switches). Trilogy boots on hardware from that same port
with the wide-mode changes in this tree.

## Credits
- **Gm0rk** — the MiSTer Wolf Unit core this port is built on (CPU, blitter,
  video, DCS sound and DSP), GPL-3.0:
  https://github.com/Gm0rk/Arcade-Midway-Wolf-Unit_MiSTer
- **EmDav** — the Analogue Pocket port: APF integration, SDRAM and PSRAM,
  fitting the Cyclone V 5CEBA4F23C8, timing, saves, and per-game settings:
  https://github.com/emdavfpga-code/openFPGA-MortalKombat3
- **finn2k1** — co-author of this package: Trilogy support, UMK3 Plus Beta 2,
  and the Wolf Unit+ release.
- **strygo** — `wolfunit-mkt`, the wide mode Trilogy needs (a second megabyte
  of program ROM at `FF000000`, 32 graphics ROMs, 8 MB of sound):
  https://github.com/strygo/wolfunit-mkt
- **blahm1d** — the Wolf Unit MiSTer core that `wolfunit-mkt` forks:
  https://github.com/blahm1d/MiSTer-cores
- **Sorgelig** — the multi-channel SDRAM controller this port's memory
  controller is adapted from, itself using parts of the hamsterworks
  Simple SDRAM Controller.
- **Analogue** — the openFPGA core template and APF framework (`src/fpga/apf`).
- **MAME** — hardware documentation used to check the original core.
- The Mortal Kombat Trilogy arcade-backport kit (rc1, 2026-12-15) builds
  `mk3trlgy.zip` from MK, MKII, MK3, UMK3, and a Mortal Kombat Trilogy
  (USA) Rev 1 PlayStation disc. That kit is separate from this core and is
  not included here.

## Installing (players)
Download [release.zip](https://github.com/finner/openFPGA-WolfUnit/releases/latest/download/release.zip)
and unzip it onto the root of the SD card. The zip is the core, the platform,
and the ROM builder. It does not contain game ROMs.

Build each `.rom` from your own files. The instructions, `build_rom.py`, and
the `.mra` recipes are in `Assets/wolfunit/common/` and
`Assets/wolfunit/common/rom_builder/` after you unzip:

- Ultimate Mortal Kombat 3 (rev 1.2) from `umk3.zip`
- Ultimate Mortal Kombat 3 Plus (Beta 2) from `umk3pb2.zip` and `umk3.zip`, saved as `Ultimate Mortal Kombat 3 Plus (Beta 2).rom`
- Mortal Kombat 3 (rev 2.1) from `mk3.zip`
- Mortal Kombat Trilogy (USA) from the converted `mk3trlgy.zip`

See `Assets/wolfunit/common/README.txt` for the commands.

## Building the bitstream (developers)
1. Quartus Prime Lite 23.1, or 22.1, with Cyclone V device support.
   The bitstream shipped here was built with 22.1std.2 Lite.
2. Open `src/fpga/ap_core.qpf`, compile (about 10 minutes).
3. Reverse the bitstream for the Pocket:
   `python3 src/tools/reverse_rbf.py src/fpga/output_files/ap_core.rbf dist/Cores/EmDav.WolfUnit+/bitstream.rbf_r`

Simulation and test harnesses are in `sim/` (Verilator).

## License
GPL-3.0-or-later, see `LICENSE`. The APF framework files keep Analogue's
terms. Mortal Kombat is a trademark of its owners; this project contains no
game code or data.
