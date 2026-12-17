#!/usr/bin/env python3
"""Generate the Analogue Pocket SD-card package for the Wolf Unit core.

    python3 src/tools/gen_pocket_package.py <out_dir> [--rbf_r path/to/bitstream.rbf_r]

Writes, under <out_dir>:
  Cores/EmDav.WolfUnit+/       core, data, video, audio, input, interact,
                                    variants JSON, icon.bin, info.txt, LICENSE
                                    (and bitstream.rbf_r if --rbf_r is given)
  Platforms/wolfunit.json, Platforms/_images/wolfunit.bin
  Assets/wolfunit/common/README.txt (how to build the .rom files)
  Assets/wolfunit/EmDav.WolfUnit+/<game>.json     one instance per game
  Presets/EmDav.WolfUnit+/Input|Interact/wolfunit/EmDav.WolfUnit+/<game>.json
                                    per-game button labels and DIP switches

Everything here is generated: edit this script, not the output. The register
addresses below are the interfaces shared with the RTL (see PACKAGING.md).

The Wolf Unit RTL and this package are GPL-3.0 (core by Gm0rk, MiSTer).
"""
import json
import os
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, '..', '..'))

AUTHOR = 'EmDav'                 # folder prefix; do not change or saves move
DISPLAY_AUTHOR = 'EmDav & finn2k1'  # shown by Pocket Sync; 31 characters maximum
CORE = 'WolfUnit+'
CORE_DIR = AUTHOR + '.' + CORE
PLATFORM = 'wolfunit'
VERSION = '0.1.0'
DATE = '2026-12-04'
URL = 'https://github.com/Gm0rk/Arcade-Midway-Wolf-Unit_MiSTer'   # TODO: the Pocket port's own repo

# ------------------------------------------------------------------ interfaces
# Data slots (data.json). The slot POSITION decides the size-table entry the
# core must write for the save (KB-001/KB-255): position 2 -> datatable word 5.
SLOT_GAME, SLOT_ROM, SLOT_NV = 0, 1, 2
ROM_ADDR = 0x00000000
# Stock images must still end before main RAM at 0x1F80000 (build_rom.py).
# Mortal Kombat Trilogy is one 0x2A00000 file; its graphics are relocated
# to SDRAM 0x2000000, so the file may pass main RAM.
ROM_MAX = 0x02A00000
NV_ADDR = 0x40000000
NV_SIZE = 0xC000          # CMOS: 24 K x 16 = 49152 bytes (MiSTer .nvm size)

# Per-game configuration block (agent 1), written by instance memory_writes.
CFG = 0x10000000
CFG_GFX_LO = CFG + 0x00   # gfx_slots[31:0]  = MRA config bytes 4,3,2,1
CFG_GFX_HI = CFG + 0x04   # gfx_slots[63:32] = MRA config bytes 8,7,6,5
CFG_YEAR = CFG + 0x08     # [11:0] security PIC year
CFG_FLAGS = CFG + 0x0C    # [0] io_remap (WWF)  [1] pal_ring (UMK3)  [2] plus  [3] trilogy wide
CFG_PROG = CFG + 0x10     # [11:0] prog_base, 8 KB units (0 = original program)
CFG_DSW = CFG + 0x14      # [15:0] default DIP word (MAME default, active as read by the CPU)
CFG_GAME = CFG + 0x18     # [2:0] game id: 0 MK3 1 UMK3 2 WWF 3 Open Ice 4 Hangtime 5 Rampage

# Interact registers (agent 4). All readable back except the actions.
IA = 0x20000000
IA_RESET = IA + 0x00      # action: write 1 -> reset pulse
IA_TEST = IA + 0x04       # [0] Service Menu (test button held while set)
IA_SERVICE = IA + 0x08    # action: write 1 -> service credit held ~8 frames
IA_TILT = IA + 0x0C       # action: write 1 -> slam tilt ~8 frames (reserved, no menu entry)
IA_ASPECT = IA + 0x10     # [1:0] scaler slot for the end-of-line word (agent 3)
IA_PAUSE = IA + 0x14      # [0] pause the board while the Pocket menu is open (default 1)
IA_DSWX = IA + 0x20       # 8 words 0x20..0x3C: [15:0] XOR masks;
                          # DSW = CFG_DSW ^ X0 ^ X1 ^ ... ^ X7 (all zero = MAME default)

G_MK3, G_UMK3, G_WWF, G_OPENICE, G_NBAHANGT, G_RMPGWT = range(6)
YEAR = {G_MK3: 1994, G_UMK3: 1994, G_WWF: 1995, G_OPENICE: 1995, G_NBAHANGT: 1996, G_RMPGWT: 1997}
DSW_DEFAULT = {G_MK3: 0xFD7D, G_UMK3: 0xFD7D, G_WWF: 0x7FFD, G_OPENICE: 0xEBBE,
               G_NBAHANGT: 0x7F7D, G_RMPGWT: 0xFBBE}

# (instance name = MRA name, setname, game id, MRA config bytes 1-8 = gfx slots, primary)
GAMES = [
    ('Ultimate Mortal Kombat 3 (rev 1.2)', 'umk3', G_UMK3, '00 01 02 03 FF 04 FF FF', True),
    ('Ultimate Mortal Kombat 3 Plus (Beta 2)', 'Ultimate Mortal Kombat 3 Plus (Beta 2)', G_UMK3, '00 01 02 03 04 05 FF FF', True),
    ('Mortal Kombat Trilogy (USA)', 'mk3trlgy', G_UMK3, '00 01 02 03 04 05 06 07', True),
    ('Ultimate Mortal Kombat 3 (rev 1.1)', 'umk3r11', G_UMK3, '00 01 02 03 FF 04 FF FF', False),
    ('Ultimate Mortal Kombat 3 (rev 1.0)', 'umk3r10', G_UMK3, '00 01 02 03 FF 04 FF FF', False),
    ('Ultimate Mortal Kombat 3 (Plus Beta II, hack)', 'umk3p', G_UMK3, '00 01 02 03 04 05 FF FF', False),
    ('Mortal Kombat 3 (rev 2.1)', 'mk3', G_MK3, '00 01 02 03 04 FF FF FF', True),
    ('Mortal Kombat 3 (rev 2.0)', 'mk3r20', G_MK3, '00 01 02 03 04 FF FF FF', False),
    ('Mortal Kombat 3 (rev 1.0)', 'mk3r10', G_MK3, '00 01 02 03 04 FF FF FF', False),
    ('Mortal Kombat 3 (rev 1 chip label p4.0)', 'mk3p40', G_MK3, '00 01 02 03 04 FF FF FF', False),
    ('WWF - Wrestlemania (rev 1.30 08-10-95)', 'wwfmania', G_WWF, '00 01 02 03 FF FF FF FF', True),
    ('WWF - Wrestlemania (rev 1.20 08-02-95)', 'wwfmaniab', G_WWF, '00 01 02 03 FF FF FF FF', False),
    ('WWF - Wrestlemania (rev 1.1 07-11-95)', 'wwfmaniac', G_WWF, '00 01 02 03 FF FF FF FF', False),
    ('WWF - Wrestlemania (proto 2.01 06-07-95)', 'wwfmaniap', G_WWF, '00 01 02 03 FF FF FF FF', False),
    ('NHL Open Ice - 2 on 2 Challenge (rev 1.21)', 'openice', G_OPENICE, '00 01 02 03 FF FF FF FF', True),
    ('NHL Open Ice - 2 on 2 Challenge (rev 1.2A)', 'openicea', G_OPENICE, '00 01 02 03 FF FF FF FF', False),
    ('NBA Hangtime (ver L1.3 10-10-96)', 'nbahangt', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', True),
    ('NBA Hangtime (ver L1.2 8-29-96)', 'nbahangtl12', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Hangtime (ver L1.1 4-16-96)', 'nbahangtl11', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Hangtime (ver M1.3 10-10-96)', 'nbahangtm13', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Hangtime (ver M1.2 8-29-96)', 'nbahangtm12', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Hangtime (ver M1.1 4-16-96)', 'nbahangtm11', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Maximum Hangtime (ver L1.03 06-09-97)', 'nbamht', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', True),
    ('NBA Maximum Hangtime (ver L1.0 11-08-96)', 'nbamhtl10', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Maximum Hangtime (ver M1.0 11-08-96)', 'nbamhtm10', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('NBA Maximum Hangtime (ver L0.9 10-30-96)', 'nbamhtp', G_NBAHANGT, '00 01 02 03 FF 04 FF FF', False),
    ('Rampage - World Tour (rev 1.3)', 'rmpgwt', G_RMPGWT, '00 01 02 03 FF FF FF FF', True),
    ('Rampage - World Tour (rev 1.1)', 'rmpgwt11', G_RMPGWT, '00 01 02 03 FF FF FF FF', False),
]


def h(v, digits=8):
    return '0x%0*X' % (digits, v)


# ------------------------------------------------------------------ DIP switches
# Each option is one interact list at its own XOR register; the value written is
# (default field ^ chosen field) << shift, so 0 is always MAME's default and the
# core needs no per-game knowledge. Option tables follow the MiSTer top
# (Arcade-Midway-Wolf-Unit.sv, "DSW"); lists are trimmed to the 16-option limit.

def onoff(name, bit, labels=('On', 'Off')):
    """A 1-bit option whose first label is the default."""
    return (name, [(labels[0], 0), (labels[1], 1 << bit)])


def field(name, shift, default, opts):
    return (name, [(n, (default ^ v) << shift) for n, v in opts])


MK_COIN = [('USA-1', 31), ('USA-2', 15), ('USA-3', 23), ('USA-4', 7), ('USA-ECA', 27), ('USA-Free Play', 3),
           ('German-1', 29), ('German-2', 13), ('German-3', 21), ('German-4', 5), ('German-Free Play', 1),
           ('French-1', 30), ('French-2', 14), ('French-3', 22), ('French-4', 6), ('French-Free Play', 2)]
COIN23 = [('USA-1', 31), ('USA-2', 30), ('USA-3', 29), ('USA-4', 28), ('USA-9', 26), ('USA-10', 25),
          ('USA-ECA', 27), ('USA-Free Play', 24), ('German-1', 23), ('German-2', 22), ('German-3', 21),
          ('German-4', 20), ('German-Free Play', 16), ('French-1', 15), ('French-2', 14), ('French-Free Play', 8)]
COIN6 = [('1', 7), ('2', 3), ('3', 5), ('4', 1), ('ECA', 6), ('Free Play', 0)]
COUNTERS3 = [('One 1/1', 3), ('One Totalizing', 2), ('Two 1/1', 1)]

DIPS = {
    'mk': [
        onoff('Violence', 15),
        onoff('Blood', 14),
        onoff('Attract Sound', 12),
        field('Coinage', 2, 31, MK_COIN),
        onoff('Coinage Source', 7, labels=('CMOS', 'Dipswitch')),
        onoff('Counters', 1, labels=('Two', 'One')),
        onoff('Bill Validator', 10, labels=('Off', 'On')),
        onoff('Test Switch (DIP)', 0, labels=('Off', 'On')),
    ],
    'wwf': [
        field('Coinage', 12, 7, COIN6),
        onoff('Coinage Source', 15, labels=('CMOS', 'Dipswitch')),
        field('Counters', 8, 3, COUNTERS3),
        onoff('Bill Validator', 6, labels=('Off', 'On')),
        onoff('Realtime Clock', 3, labels=('No', 'Yes')),
        onoff('Powerup Test', 1, labels=('Off', 'On')),
        onoff('Test Switch (DIP)', 0, labels=('Off', 'On')),
    ],
    'hangtime': [
        field('Coinage', 12, 7, COIN6),
        onoff('Coinage Source', 15, labels=('CMOS', 'Dipswitch')),
        field('Country', 10, 3, [('USA', 3), ('French', 2), ('German', 1)]),
        field('Counters', 8, 3, COUNTERS3),
        onoff('Cabinet', 7, labels=('2-player', '4-player')),
        onoff('Powerup Test', 1, labels=('Off', 'On')),
        onoff('Test Switch (DIP)', 0, labels=('Off', 'On')),
    ],
    'openice': [
        field('Coinage', 1, 31, COIN23),
        onoff('Coinage Source', 0, labels=('CMOS', 'Dipswitch')),
        onoff('Counters', 6, labels=('Two', 'One')),
        onoff('Attract Sound', 9),
        onoff('Bill Validator', 8, labels=('Off', 'On')),
        onoff('Cabinet', 12, labels=('2-player', '4-player')),
        onoff('Head Size', 11, labels=('Normal', 'Large')),
        onoff('Test Switch (DIP)', 15, labels=('Off', 'On')),
    ],
    'rampage': [
        field('Coinage', 1, 31, COIN23),
        onoff('Coinage Source', 0, labels=('CMOS', 'Dipswitch')),
        onoff('Counters', 6, labels=('Two', 'One')),
        onoff('Bill Validator', 8, labels=('Off', 'On')),
        onoff('Powerup Test', 10, labels=('Off', 'On')),
        onoff('Test Switch (DIP)', 15, labels=('Off', 'On')),
    ],
}

FAMILY = {G_MK3: 'mk', G_UMK3: 'mk', G_WWF: 'wwf', G_OPENICE: 'openice',
          G_NBAHANGT: 'hangtime', G_RMPGWT: 'rampage'}

# ------------------------------------------------------------------ buttons
# Pocket key -> label, per layout. The RTL (agent 4) maps the same keys to the
# MAME port bits for the layout picked by CFG_GAME (see PACKAGING.md).
BUTTONS = {
    'mk': [('pad_btn_y', 'High Punch'), ('pad_btn_b', 'Low Punch'), ('pad_btn_x', 'High Kick'),
           ('pad_btn_a', 'Low Kick'), ('pad_trig_r', 'Block'), ('pad_trig_l', 'Run'),
           ('pad_btn_start', 'Start'), ('pad_btn_select', 'Coin')],
    'wwf': [('pad_btn_y', 'Punch'), ('pad_trig_r', 'Defense'), ('pad_btn_x', 'Power Punch'),
            ('pad_btn_b', 'Kick'), ('pad_btn_a', 'Power Kick'),
            ('pad_btn_start', 'Start'), ('pad_btn_select', 'Coin')],
    'team': [('pad_trig_r', 'Turbo'), ('pad_btn_b', 'Shoot / Block'), ('pad_btn_a', 'Pass / Steal'),
             ('pad_btn_start', 'Start'), ('pad_btn_select', 'Coin')],
    'rampage': [('pad_btn_b', 'Jump'), ('pad_btn_y', 'Punch'), ('pad_btn_x', 'Kick'),
                ('pad_btn_start', 'Start'), ('pad_btn_select', 'Coin')],
}
BTN_FAMILY = {G_MK3: 'mk', G_UMK3: 'mk', G_WWF: 'wwf', G_OPENICE: 'team',
              G_NBAHANGT: 'team', G_RMPGWT: 'rampage'}


# ------------------------------------------------------------------ JSON builders
def core_json():
    return {'core': {
        'magic': 'APF_VER_1',
        'metadata': {
            'platform_ids': [PLATFORM],
            'shortname': CORE,
            'description': 'Midway Wolf Unit arcade. Core by Gm0rk (MiSTer), GPL-3.0',
            'author': DISPLAY_AUTHOR,
            'url': URL,
            'version': VERSION,
            'date_release': DATE,
        },
        'framework': {
            'target_product': 'Analogue Pocket',
            'version_required': '1.1',
            'sleep_supported': False,
            'dock': {'supported': True, 'analog_output': False},
            'hardware': {'link_port': False, 'cartridge_adapter': -1},
        },
        'cores': [{'name': 'default', 'id': 0, 'filename': 'bitstream.rbf_r'}],
    }}


def data_json():
    return {'data': {'magic': 'APF_VER_1', 'data_slots': [
        {   # position 0: instance JSON picked in the game browser
            'name': 'Arcade Game', 'id': SLOT_GAME, 'required': True,
            'parameters': '0x113',          # reloadable, core-specific, instance JSON, full reload
            'extensions': ['json'], 'address': '',
        },
        {   # position 1: game ROM image from build_rom.py, platform common folder
            'name': 'Game ROM', 'id': SLOT_ROM, 'required': True,
            'parameters': '0x108',          # read-only (+ full reload, as shipping arcade cores)
            'extensions': ['rom'], 'size_maximum': h(ROM_MAX), 'address': h(ROM_ADDR),
        },
        {   # position 2: CMOS. The core must write NV_SIZE into datatable word 5.
            'name': 'CMOS', 'id': SLOT_NV, 'required': False, 'nonvolatile': True,
            'parameters': '0x22',           # core-specific, init with 0xFF when missing
            'extensions': ['sav'], 'size_maximum': h(NV_SIZE), 'address': h(NV_ADDR),
        },
    ]}}


def video_json():
    # native 400 x 254 at 54.7 Hz (MAME midwunit visible area). Slot picked by the
    # core's end-of-line word from IA_ASPECT.
    return {'video': {
        'magic': 'APF_VER_1',
        'scaler_modes': [
            {'width': 400, 'height': 254, 'aspect_w': 4, 'aspect_h': 3, 'rotation': 0, 'mirror': 0},
            # handheld 1600 x 1270: x4 wide, x5 tall (pixel aspect 0.8, close to the monitor's 0.85)
            {'width': 400, 'height': 254, 'aspect_w': 160, 'aspect_h': 127, 'rotation': 0, 'mirror': 0},
            # square pixels: handheld 1600 x 1016, x4 both ways
            {'width': 400, 'height': 254, 'aspect_w': 200, 'aspect_h': 127, 'rotation': 0, 'mirror': 0},
        ],
        'display_modes': [{'id': '0x10'}, {'id': '0x30'}, {'id': '0x40'}],
    }}


def audio_json():
    return {'audio': {'magic': 'APF_VER_1'}}


def input_json(family):
    return {'input': {'magic': 'APF_VER_1', 'controllers': [
        {'type': 'default', 'mappings': [
            {'id': i, 'name': name, 'key': key} for i, (key, name) in enumerate(BUTTONS[family])]}
        for _ in range(2)]}}


def generic_vars():
    return [
        {'name': 'Reset Game', 'id': 1, 'type': 'action', 'enabled': True,
         'address': h(IA_RESET), 'value': 1, 'writeonly': True},
        {'name': 'Service Menu', 'id': 2, 'type': 'check', 'enabled': True,
         'address': h(IA_TEST), 'persist': False, 'defaultval': 0, 'value': 1, 'value_off': 0},
        {'name': 'Service Credit', 'id': 3, 'type': 'action', 'enabled': True,
         'address': h(IA_SERVICE), 'value': 1, 'writeonly': True},
        {'name': 'Screen Shape', 'id': 4, 'type': 'list', 'enabled': True,
         'address': h(IA_ASPECT), 'persist': True, 'defaultval': 0,
         'options': [{'value': 0, 'name': 'Arcade 4:3'},
                     {'value': 1, 'name': 'Integer 4x5'},
                     {'value': 2, 'name': 'Square Pixels'}]},
        {'name': 'Pause in Menu', 'id': 5, 'type': 'check', 'enabled': True,
         'address': h(IA_PAUSE), 'persist': True, 'defaultval': 1, 'value': 1, 'value_off': 0},
    ]


def interact_json(family=None):
    v = generic_vars()
    if family:
        for i, (name, opts) in enumerate(DIPS[family]):
            assert i < 8
            v.append({'name': name, 'id': 0x100 + i, 'type': 'list', 'enabled': True,
                      'address': h(IA_DSWX + 4 * i), 'persist': True, 'defaultval': 0,
                      'options': [{'value': h(x, 4), 'name': n} for n, x in opts]})
    return {'interact': {'magic': 'APF_VER_1', 'variables': v, 'messages': []}}


def variants_json():
    return {'variants': {'magic': 'APF_VER_1', 'variant_list': []}}


# Per-game config registers 0x10000000..0x10000018 (GFX_LO, GFX_HI, YEAR, FLAGS, ALT,
# DSW, GAME), decoded from each MRA's ROM index 1 with build_rom.config_regs().
CFG_REGS = {
    'Mortal Kombat 3 (rev 1 chip label p4.0)': [0x03020100, 0xFFFFFF04, 0x000007CA, 0x00000000, 0x00000000, 0x0000FD7D, 0x00000000],
    'Mortal Kombat 3 (rev 1.0)': [0x03020100, 0xFFFFFF04, 0x000007CA, 0x00000000, 0x00000000, 0x0000FD7D, 0x00000000],
    'Mortal Kombat 3 (rev 2.0)': [0x03020100, 0xFFFFFF04, 0x000007CA, 0x00000000, 0x00000000, 0x0000FD7D, 0x00000000],
    'Mortal Kombat 3 (rev 2.1)': [0x03020100, 0xFFFFFF04, 0x000007CA, 0x00000000, 0x00000000, 0x0000FD7D, 0x00000000],
    # Trilogy: wide bit and identity gfx slots. The Pocket accepts 16 instance
    # memory writes; attract/stage/level are hardwired off in this build.
    'Mortal Kombat Trilogy (USA)': [0x03020100, 0x07060504, 0x000007CA, 0x0000000A, 0x00000000, 0x0000FD7D, 0x00000001],
    'NBA Hangtime (ver L1.1 4-16-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Hangtime (ver L1.2 8-29-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Hangtime (ver L1.3 10-10-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Hangtime (ver M1.1 4-16-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Hangtime (ver M1.2 8-29-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Hangtime (ver M1.3 10-10-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Maximum Hangtime (ver L0.9 10-30-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Maximum Hangtime (ver L1.0 11-08-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Maximum Hangtime (ver L1.03 06-09-97)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NBA Maximum Hangtime (ver M1.0 11-08-96)': [0x03020100, 0xFFFF04FF, 0x000007CC, 0x00000000, 0x00000000, 0x00007F7D, 0x00000024],
    'NHL Open Ice - 2 on 2 Challenge (rev 1.21)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000000, 0x00000000, 0x0000EBBE, 0x00000023],
    'NHL Open Ice - 2 on 2 Challenge (rev 1.2A)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000000, 0x00000000, 0x0000EBBE, 0x00000023],
    'Rampage - World Tour (rev 1.1)': [0x03020100, 0xFFFFFFFF, 0x000007CD, 0x00000000, 0x00000000, 0x0000FBBE, 0x00000035],
    'Rampage - World Tour (rev 1.3)': [0x03020100, 0xFFFFFFFF, 0x000007CD, 0x00000000, 0x00000000, 0x0000FBBE, 0x00000035],
    'Ultimate Mortal Kombat 3 (Plus Beta II, hack)': [0x03020100, 0xFFFF0504, 0x000007CA, 0x00000006, 0x00000000, 0x0000FD7D, 0x00000001],
    'Ultimate Mortal Kombat 3 Plus (Beta 2)': [0x03020100, 0xFFFF0504, 0x000007CA, 0x00000006, 0x00000000, 0x0000FD7D, 0x00000001],
    'Ultimate Mortal Kombat 3 (rev 1.0)': [0x03020100, 0xFFFF04FF, 0x000007CA, 0x00000002, 0x00000C81, 0x0000FD7D, 0x00000001],
    'Ultimate Mortal Kombat 3 (rev 1.1)': [0x03020100, 0xFFFF04FF, 0x000007CA, 0x00000002, 0x00000C81, 0x0000FD7D, 0x00000001],
    'Ultimate Mortal Kombat 3 (rev 1.2)': [0x03020100, 0xFFFF04FF, 0x000007CA, 0x00000002, 0x00000C81, 0x0000FD7D, 0x00000001],
    'WWF - Wrestlemania (proto 2.01 06-07-95)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000001, 0x00000000, 0x00007FFD, 0x00000012],
    'WWF - Wrestlemania (rev 1.1 07-11-95)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000001, 0x00000000, 0x00007FFD, 0x00000012],
    'WWF - Wrestlemania (rev 1.20 08-02-95)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000001, 0x00000000, 0x00007FFD, 0x00000012],
    'WWF - Wrestlemania (rev 1.30 08-10-95)': [0x03020100, 0xFFFFFFFF, 0x000007CB, 0x00000001, 0x00000000, 0x00007FFD, 0x00000012],
}


def instance_json(setname, gid, gfx, name=None):
    b = [int(x, 16) for x in gfx.split()]
    lo = b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24
    hi = b[4] | b[5] << 8 | b[6] << 16 | b[7] << 24
    flags = (1 if gid == G_WWF else 0) | (2 if gid == G_UMK3 else 0)
    writes = [(CFG_GFX_LO, lo), (CFG_GFX_HI, hi), (CFG_YEAR, YEAR[gid]), (CFG_FLAGS, flags),
              (CFG_PROG, 0), (CFG_DSW, DSW_DEFAULT[gid]), (CFG_GAME, gid)]
    if name in CFG_REGS:                       # authoritative values from the MRA (build_rom.py)
        writes = [(CFG + 4 * i, v) for i, v in enumerate(CFG_REGS[name])]
    return {'instance': {
        'magic': 'APF_VER_1',
        'variant_select': {'id': 0, 'select': False},
        'data_path': '',
        'data_slots': [{'id': SLOT_ROM, 'filename': setname + '.rom'},
                       {'id': SLOT_NV, 'filename': setname + '.sav'}],
        'memory_writes': [{'address': h(a), 'data': h(d)} for a, d in writes],
    }}


INFO_TXT = """Midway Wolf Unit arcade core for Analogue Pocket
Version %s (%s)

Games: Mortal Kombat 3, Ultimate Mortal Kombat 3,
WWF WrestleMania, 2 On 2 Open Ice Challenge,
NBA Hangtime, NBA Maximum Hangtime,
Rampage World Tour.

Game hardware RTL (TMS34010 board, DCS sound,
ADSP-2105): Gm0rk's Wolf Unit MiSTer core.
Pocket port: EmDav & finn2k1.

License: GPL-3.0-or-later (see LICENSE).
Source: %s

ROMs are not included. Build each .rom file
from your own MAME set; see
Assets/wolfunit/common/README.txt.

Controls (fighting games): Y High Punch,
B Low Punch, X High Kick, A Low Kick,
R Block, L Run, Select Coin, Start Start.
Settings: Core Settings has the DIP switches,
Service Menu and Service Credit.
""" % (VERSION, DATE, URL)

README_ROMS = """How to make the .rom files for the Wolf Unit core
================================================

The core loads one file per game from this folder (Assets/wolfunit/common/).
Each file is the game's MAME ROM set combined in the order of the core's MRA
recipe (the same layout the MiSTer core uses):

  0x000000  program ROM, 1 MB, 16-bit little endian
  0x100000  DCS sound ROMs, 4 x 1 MB
  0x500000  security PIC, 8 KB
  0x502000  graphics, the used 4 MB slots of MAME's video region
  ...       (UMK3 and MK3 sets also carry a patched copy of the program ROM)

A stock file must be smaller than 0x1F80000 bytes (31.5 MB). Mortal Kombat
Trilogy is one file, mk3trlgy.rom (44,040,192 bytes), built from the converted
mk3trlgy.zip rather than a MAME zip: program 2 MB, sound 8 MB at 0x200000,
graphics 32 MB at 0xA00000.

1. Get the MAME ROM zips for the games you own (current MAME naming; parent
   zips are needed for clones, e.g. umk3.zip for umk3r11).
2. Run the builder from the core's source package (Python 3):

     python3 build_rom.py "<recipe>.mra" <zips and/or folders> -o umk3.rom

   e.g.  python3 build_rom.py "Ultimate Mortal Kombat 3 (rev 1.2).mra" umk3.zip -o umk3.rom
3. Copy the result here under the file name the game's entry expects:

     umk3.rom           Ultimate Mortal Kombat 3 (rev 1.2)
     Ultimate Mortal Kombat 3 Plus (Beta 2).rom   from umk3pb2.zip and umk3.zip
     mk3trlgy.rom  Mortal Kombat Trilogy (USA), from the converted mk3trlgy.zip
     umk3r11.rom   Ultimate Mortal Kombat 3 (rev 1.1)
     umk3r10.rom   Ultimate Mortal Kombat 3 (rev 1.0)
     umk3p.rom     Ultimate Mortal Kombat 3 (Plus Beta II, hack)
     mk3.rom       Mortal Kombat 3 (rev 2.1)
     mk3r20.rom    Mortal Kombat 3 (rev 2.0)
     mk3r10.rom    Mortal Kombat 3 (rev 1.0)
     mk3p40.rom    Mortal Kombat 3 (rev 1 chip label p4.0)
     wwfmania.rom  WWF WrestleMania (rev 1.30)
     wwfmaniab.rom WWF WrestleMania (rev 1.20)
     wwfmaniac.rom WWF WrestleMania (rev 1.1)
     wwfmaniap.rom WWF WrestleMania (proto 2.01)
     openice.rom   2 On 2 Open Ice Challenge (rev 1.21)
     openicea.rom  2 On 2 Open Ice Challenge (rev 1.2A)
     nbahangt.rom  NBA Hangtime (L1.3)   and nbahangtl12/l11/m13/m12/m11
     nbamht.rom    NBA Maximum Hangtime (L1.03)  and nbamhtl10/m10/p
     rmpgwt.rom    Rampage World Tour (rev 1.3)  and rmpgwt11

Saves (the game's CMOS: settings, audits, high scores) are written by the
Pocket to /Saves/wolfunit/EmDav.WolfUnit+/<setname>.sav, 49152 bytes.
A MiSTer .nvm file of this core can be used if its byte order matches (to
be confirmed on hardware). A .sav of any other size stops the core from
starting; delete it to start with a fresh CMOS.

No ROM data is distributed with this core.
"""


# ------------------------------------------------------------------ art (original)
def _art():
    from PIL import Image, ImageDraw, ImageFont
    return Image, ImageDraw, ImageFont


def wolf_head(draw, ox, oy, s, fill=255):
    """Geometric wolf-head silhouette (generic, original): s = size in pixels."""
    p = lambda x, y: (ox + x * s, oy + y * s)
    # head: ears, cheeks, muzzle point
    draw.polygon([p(0.10, 0.00), p(0.32, 0.30), p(0.68, 0.30), p(0.90, 0.00), p(0.95, 0.45),
                  p(0.80, 0.70), p(0.50, 1.00), p(0.20, 0.70), p(0.05, 0.45)], fill=fill)
    # eyes (cut out)
    draw.polygon([p(0.26, 0.48), p(0.42, 0.53), p(0.30, 0.58)], fill=0)
    draw.polygon([p(0.74, 0.48), p(0.58, 0.53), p(0.70, 0.58)], fill=0)
    # nose
    draw.polygon([p(0.42, 0.80), p(0.58, 0.80), p(0.50, 0.90)], fill=0)


def to_pocket_bin(img):
    """Upright 8-bit image -> Pocket 16-bit format: rotated 90 deg CCW, bytes [Y, 0]."""
    r = img.rotate(90, expand=True)
    out = bytearray()
    for y in r.tobytes():
        out += bytes((y, 0))
    return bytes(out)


def make_icon():
    Image, ImageDraw, _ = _art()
    big = Image.new('L', (36 * 8, 36 * 8), 0)
    wolf_head(ImageDraw.Draw(big), 16, 24, 256)
    img = big.resize((36, 36), Image.LANCZOS)
    img = img.point(lambda v: 255 if v > 110 else 0)
    data = to_pocket_bin(img)
    assert len(data) == 36 * 36 * 2
    return data, img


def make_platform_image():
    Image, ImageDraw, ImageFont = _art()
    W, H, k = 521, 165, 4
    big = Image.new('L', (W * k, H * k), 0)
    d = ImageDraw.Draw(big)
    wolf_head(d, 22 * k, 22 * k, 120 * k)
    fdir = '/usr/share/fonts/truetype/google-fonts/'
    try:
        f1 = ImageFont.truetype(fdir + 'Poppins-Bold.ttf', 56 * k)
        f2 = ImageFont.truetype(fdir + 'Poppins-Bold.ttf', 20 * k)
    except OSError:
        f1 = f2 = ImageFont.load_default()
    d.text((168 * k, 26 * k), 'WOLF UNIT', font=f1, fill=255)
    d.rectangle([170 * k, 112 * k, 500 * k, 115 * k], fill=160)
    d.text((170 * k, 122 * k), 'ARCADE   1994 - 1997', font=f2, fill=200)
    img = big.resize((W, H), Image.LANCZOS)
    data = to_pocket_bin(img)
    assert len(data) == W * H * 2
    return data, img


# ------------------------------------------------------------------ write
def dump(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', newline='\n') as f:
        json.dump(obj, f, indent=4, ensure_ascii=True)
        f.write('\n')


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 1
    out = argv[1]
    rbf_r = argv[argv.index('--rbf_r') + 1] if '--rbf_r' in argv else None
    previews = '--previews' in argv

    cdir = os.path.join(out, 'Cores', CORE_DIR)
    dump(os.path.join(cdir, 'core.json'), core_json())
    dump(os.path.join(cdir, 'data.json'), data_json())
    dump(os.path.join(cdir, 'video.json'), video_json())
    dump(os.path.join(cdir, 'audio.json'), audio_json())
    dump(os.path.join(cdir, 'input.json'), input_json('mk'))
    dump(os.path.join(cdir, 'interact.json'), interact_json(None))
    dump(os.path.join(cdir, 'variants.json'), variants_json())
    with open(os.path.join(cdir, 'info.txt'), 'w', newline='\n') as f:
        f.write(INFO_TXT)
    lic = os.path.join(REPO, 'src', 'fpga', 'wolf', 'LICENSE-GPL3')
    if os.path.exists(lic):
        shutil.copyfile(lic, os.path.join(cdir, 'LICENSE'))
    if rbf_r:
        shutil.copyfile(rbf_r, os.path.join(cdir, 'bitstream.rbf_r'))

    icon, icon_img = make_icon()
    with open(os.path.join(cdir, 'icon.bin'), 'wb') as f:
        f.write(icon)

    pdir = os.path.join(out, 'Platforms')
    dump(os.path.join(pdir, PLATFORM + '.json'), {'platform': {
        'category': 'Arcade', 'name': 'Wolf Unit+', 'year': 1994, 'manufacturer': 'Midway'}})
    plat, plat_img = make_platform_image()
    os.makedirs(os.path.join(pdir, '_images'), exist_ok=True)
    with open(os.path.join(pdir, '_images', PLATFORM + '.bin'), 'wb') as f:
        f.write(plat)
    if previews:
        icon_img.resize((144, 144)).save(os.path.join(out, '..', 'icon_preview.png'))
        plat_img.save(os.path.join(out, '..', 'platform_preview.png'))

    common = os.path.join(out, 'Assets', PLATFORM, 'common')
    os.makedirs(common, exist_ok=True)
    with open(os.path.join(common, 'README.txt'), 'w', newline='\n') as f:
        f.write(README_ROMS)

    adir = os.path.join(out, 'Assets', PLATFORM, CORE_DIR)
    rel = os.path.join(PLATFORM, CORE_DIR)
    for name, setname, gid, gfx, _primary in GAMES:
        dump(os.path.join(adir, name + '.json'), instance_json(setname, gid, gfx, name))
        dump(os.path.join(out, 'Presets', CORE_DIR, 'Interact', rel, name + '.json'),
             interact_json(FAMILY[gid]))
        dump(os.path.join(out, 'Presets', CORE_DIR, 'Input', rel, name + '.json'),
             input_json(BTN_FAMILY[gid]))
    print('package written to', out, '(%d games)' % len(GAMES))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
