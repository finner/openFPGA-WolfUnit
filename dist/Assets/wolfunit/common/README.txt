How to make the ROM files for Mortal Kombat 3 / Ultimate Mortal Kombat 3 / Trilogy
==================================================================================

No game ROMs come with this core. You build each game's .rom file once
and put it in this folder (Assets/wolfunit/common/ on your SD card).

You need: a computer with Python 3 (python.org; no extra packages). MK3 and
UMK3 use the MAME ROM zip (current MAME naming). Trilogy uses the
mk3trlgy.zip produced by the trilogy conversion kit (the MiSTer / MAME
copy), not the PlayStation disc and not the raw MAME zips.

  Game                                 Source zip      File to make
  Ultimate Mortal Kombat 3 (rev 1.2)   umk3.zip        umk3.rom      (27,271,168 bytes)
  Mortal Kombat 3 (rev 2.1)            mk3.zip         mk3.rom       (26,222,592 bytes)
  Mortal Kombat Trilogy (USA)          mk3trlgy.zip    mk3trlgy.rom  (44,040,192 bytes)

Steps (Windows example; use python3 on Mac/Linux):

  1. Copy your umk3.zip, mk3.zip, and/or the converted mk3trlgy.zip into the
     rom_builder folder next to this file.
  2. Open a terminal in the rom_builder folder (on Windows: open the folder
     in File Explorer, type cmd in the address bar, press Enter).
  3. Run:
       python build_rom.py "Ultimate Mortal Kombat 3 (rev 1.2).mra" umk3.zip -o ..\umk3.rom
       python build_rom.py "Mortal Kombat 3 (rev 2.1).mra" mk3.zip -o ..\mk3.rom
       python build_rom.py "Mortal Kombat Trilogy (USA).mra" mk3trlgy.zip -o ..\mk3trlgy.rom
     The tool checks every ROM chip by CRC and stops with a message if one
     is missing or wrong.
  4. The .rom files are now in Assets/wolfunit/common/. You can delete
     the zips from rom_builder.

On the Pocket the games are under Arcade > Mortal Kombat 3.

Saves (settings, audits, high scores) are written when you quit the core,
to /Saves/wolfunit/EmDav.WolfUnit/<game>.sav (49,152 bytes). If the
core ever refuses to start, delete that .sav to start fresh.
