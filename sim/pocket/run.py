#!/usr/bin/env python3
"""Whole-core simulation of the Pocket top level (core_top) with Verilator.

  run.py [--core DIR] [--rom FILE] [--frames LIST] [--exit N] [--out DIR] ...

The RTL file list comes from the Quartus project (DIR/src/fpga/ap_core.qsf and
the .qip files it names), minus the Quartus-only files that the models in
models/ replace, so a merged core_top with new files builds without editing
this script. The host script (what the Pocket does over the bridge) is
written from the options: data slot 1 = the ROM file at bridge address 0,
optional data slot 2 = a save file at 0x40000000, the configuration
register writes, 008F, RTC, Ready to Run, Reset Exit, N frames.

Configuration writes: --cfg FILE takes "ADDR DATA" lines (hex) or an
instance JSON with "memory_writes" (address/data); the default is the
baseline core_top's registers at 0x20000000 for UMK3 (simroms umk3.cfg).

Exit code 0 when the run had no errors (frames compare is informative).
"""
import argparse, json, os, re, subprocess, sys, shutil, hashlib

HERE = os.path.dirname(os.path.abspath(__file__))
SCRATCH = os.environ.get('WU_AGENTS', '/tmp/claude-0/s/399144286523/scratchpad/agents')   # default data locations

# files the simulation models replace or never needs (basename match)
EXCLUDE = {'apf_top.v', 'io_bridge_peripheral.v', 'io_pad_controller.v', 'mf_ddio_bidir_12.v',
           'mf_datatable.v', 'mf_pllbase.v', 'mf_pllbase_0002.v', 'pin_ddio_clk.v'}

# baseline core_top (fit test): cfg[] at 0x20000000, one 32-bit word each
BASELINE_CFG = [
    (0x20000000, 0x03020100),   # gfx_slots[31:0]  (umk3.cfg: slots 00 01 02 03 ff 04 ff ff)
    (0x20000004, 0xFFFF04FF),   # gfx_slots[63:32]
    (0x20000008, 1994),         # year
    (0x2000000C, 0x00000002),   # io_remap 0, pal_ring 1 (UMK3)
    (0x20000010, 0x00000000),   # prog_base (original program)
    (0x20000014, 0x0000FD7D),   # DIP switches
]


def qsf_files(qsf):
    """(files, include dirs) from a qsf and the qips it names, in order."""
    files, incs = [], []
    def rd(path, base):
        for line in open(path, encoding='latin-1'):
            line = line.strip()
            if line.startswith('#'):
                continue
            m = re.match(r'set_global_assignment\s+(?:-library\s+\S+\s+)?-name\s+(\S+)\s+(.*)$', line)
            if not m:
                continue
            kind, arg = m.group(1), m.group(2).strip()
            j = re.match(r'\[file join \$::quartus\((?:qip|sip)_path\)\s+"?([^"\]]+)"?\]', arg)
            rel = j.group(1) if j else arg.strip('"')
            full = os.path.normpath(os.path.join(base, rel))
            if kind in ('SYSTEMVERILOG_FILE', 'VERILOG_FILE'):
                if os.path.basename(full) not in EXCLUDE and full not in files:
                    files.append(full)
                    d = os.path.dirname(full)
                    if d not in incs:
                        incs.append(d)
            elif kind == 'QIP_FILE':
                if os.path.exists(full):
                    rd(full, os.path.dirname(full))
            elif kind == 'SEARCH_PATH':
                incs.append(full)
    rd(qsf, os.path.dirname(qsf))
    return files, incs


def cfg_writes(path):
    if not path:
        return BASELINE_CFG
    if path == 'none':
        return []
    txt = open(path).read()
    if txt.lstrip().startswith('{'):
        j = json.loads(txt)
        mw = j.get('instance', j).get('memory_writes', [])
        out = []
        for w in mw:
            a, d = w['address'], w['data']
            a = int(a, 0) if isinstance(a, str) else a
            d = int(d, 0) if isinstance(d, str) else d
            out.append((a, d))
        return out
    out = []
    for line in txt.splitlines():
        line = line.split('#')[0].split()
        if len(line) >= 2:
            out.append((int(line[0], 16), int(line[1], 16)))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--core', default=os.path.abspath(os.path.join(HERE, '..', '..')), help='core root (has src/fpga/ap_core.qsf)')
    ap.add_argument('--rom', default=os.path.join(SCRATCH, 'b5', 'roms', 'umk3.rom'))
    ap.add_argument('--save', help='data slot 2 file (CMOS) to load at 0x40000000')
    ap.add_argument('--save-addr', default='40000000')
    ap.add_argument('--save-out', help='read data slot 2 back at the end (Quit) into this file')
    ap.add_argument('--save-size', type=lambda s: int(s, 0), default=0xC000)
    ap.add_argument('--cfg', help='config writes: "ADDR DATA" lines, an instance JSON (memory_writes), or none')
    ap.add_argument('--extra', action='append', default=[], help='extra script line(s) before Reset Exit, e.g. "WRITE 20000100 1"')
    ap.add_argument('--frames', default='1,5,10,20,40,60', help='frames to dump')
    ap.add_argument('--every', type=int, default=0, help='also dump every Nth frame')
    ap.add_argument('--exit', type=int, default=60, help='run this many frames after Reset Exit')
    ap.add_argument('--out', default=os.path.join(HERE, 'out'))
    ap.add_argument('--obj', default=None, help='Verilator build dir (default: <out>/obj)')
    ap.add_argument('--preload', action='store_true', help='slot 1 straight into the SDRAM model except --bridge-kb at each end')
    ap.add_argument('--bridge-kb', type=int, default=64)
    ap.add_argument('--wr-cycles', type=int, default=64, help='clk_74a cycles per bridge write (the real bridge: 64-88)')
    ap.add_argument('--boot-wait-us', type=int, default=1000, help='time before the first status poll (the Pocket waits 100 ms)')
    ap.add_argument('--wav', action='store_true')
    ap.add_argument('--ref', default=os.path.join(SCRATCH, 'a2', 'board', 'out_orig'), help='reference frames to compare with')
    ap.add_argument('--press', help='pad 1: FRAME:KEYHEX:LEN')
    ap.add_argument('--timeout-ms', type=int, default=0, help='simulated run limit (default: 20 ms a frame + 1 s)')
    ap.add_argument('--define', action='append', default=[], help='extra Verilator -D (e.g. PSRAM_OE=dut.fs.ps_dq_oe)')
    ap.add_argument('--no-build', action='store_true')
    ap.add_argument('--build-only', action='store_true')
    ap.add_argument('--trace', action='store_true', help='build with --trace-fst (slow)')
    a = ap.parse_args()

    os.makedirs(a.out, exist_ok=True)
    obj = a.obj or os.path.join(a.out, 'obj')
    qsf = os.path.join(a.core, 'src', 'fpga', 'ap_core.qsf')
    files, incs = qsf_files(qsf)
    models = [os.path.join(HERE, 'models', f) for f in ('altera_sim.sv', 'sdram_model.sv', 'psram_model.v')]
    alt = os.path.join(SCRATCH, 'ref', 'wolf_mister', 'sim', 'altsyncram.sv')
    if not os.path.exists(alt):
        alt = os.path.join(HERE, 'models', 'altsyncram.sv')
    models.append(alt)
    allf = models + files + [os.path.join(HERE, 'sim_pocket.sv')]
    with open(os.path.join(a.out, 'files.f'), 'w') as f:
        f.write('\n'.join(allf) + '\n')

    exe = os.path.join(obj, 'Vsim_pocket')
    if not a.no_build:
        cmd = ['verilator', '--cc', '--exe', '--build', '--timing', '-j', '2', '-O3',
               '--x-assign', 'fast', '--x-initial', 'fast', '--noassert',
               '-Wno-fatal', '-Wno-lint', '-Wno-style', '-Wno-WIDTH', '-Wno-BLKSEQ', '-Wno-PINMISSING',
               '-Wno-MULTIDRIVEN', '-Wno-TIMESCALEMOD', '-Wno-INITIALDLY', '-Wno-UNOPTFLAT',
               '--timescale', '1ns/1ps', '--top-module', 'sim_pocket', '-DSIMULATION',
               '-Mdir', obj, '-o', 'Vsim_pocket', '-CFLAGS', '-O2 -std=c++20']
        cmd += ['-D' + d for d in a.define]
        if a.trace:
            cmd += ['--trace-fst']
        cmd += ['-I' + d for d in incs]
        cmd += allf + [os.path.join(HERE, 'tb_pocket.cpp')]
        print('building', obj, '(%d RTL files from %s)' % (len(files), qsf), flush=True)
        with open(os.path.join(a.out, 'build.log'), 'w') as log:
            r = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT)
        if r.returncode:
            print('build failed, see', os.path.join(a.out, 'build.log'))
            print(open(os.path.join(a.out, 'build.log')).read()[-4000:])
            return 2
    if a.build_only:
        return 0

    # the host script
    rom_size = os.path.getsize(a.rom)
    sc = []
    sc.append('WAIT_US %d' % a.boot_wait_us)
    sc.append('STATUS 2')                          # booting -> setup
    sc.append('HOSTCMD 00B1 0 0 0')                # cartridge adapter notify (none)
    for addr, data in cfg_writes(a.cfg):
        sc.append('WRITE %08x %08x' % (addr, data))
    sc.append('DATATABLE 0 1 %x' % rom_size)
    if a.save:
        sc.append('DATATABLE 1 2 %x' % os.path.getsize(a.save))
    sc.append('SLOT 1 0 %x %s' % (rom_size, os.path.abspath(a.rom)))
    if a.save:
        sc.append('SLOT 2 %s %x %s' % (a.save_addr, os.path.getsize(a.save), os.path.abspath(a.save)))
    sc.append('HOSTCMD 008F 0 0 0')                # data slot access all complete
    sc.append('HOSTCMD 0090 6750c000 20261204 00120000')   # RTC
    sc.append('WAIT_RTR 2000')
    sc.append('CHECK_SDRAM 0 %x %s' % (rom_size, os.path.abspath(a.rom)))
    sc.extend(a.extra)
    sc.append('HOSTCMD 0011 0 0 0')                # Reset Exit
    sc.append('RUN_FRAMES %d' % a.exit)
    if a.save_out:
        sc.append('HOSTCMD 0010 0 0 0')            # Reset Enter (Quit)
        sc.append('READ_SLOT 2 %s %x %s' % (a.save_addr, a.save_size, os.path.abspath(a.save_out)))
    sc.append('END')
    script = os.path.join(a.out, 'host_script.txt')
    open(script, 'w').write('\n'.join(sc) + '\n')

    args = [exe, '+script=' + script, '+outdir=' + a.out, '+frames=' + a.frames, '+every=%d' % a.every,
            '+wr_cycles=%d' % a.wr_cycles, '+timeout_ms=%d' % (a.timeout_ms or a.exit * 20 + 1000)]
    if a.preload:
        args += ['+preload', '+bridge_kb=%d' % a.bridge_kb]
    if a.wav:
        args += ['+wav=' + os.path.join(a.out, 'audio.wav')]
    if a.press:
        args += ['+press=' + a.press]
    print(' '.join(args), flush=True)
    logp = os.path.join(a.out, 'run.log')
    with open(logp, 'w') as log:
        p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for line in p.stdout:
            log.write(line); log.flush()
            sys.stdout.write(line); sys.stdout.flush()
        p.wait()
    res = open(logp).read()
    ok = re.search(r'RESULT: \d+ frames .*?, (\d+) errors', res)
    rc = 0 if ok and ok.group(1) == '0' else 1

    # compare with the board simulation's frames (same frame numbers, +-1 for the vs/vblank count)
    if a.ref and os.path.isdir(a.ref):
        print('frame compare with', a.ref)
        for fn in sorted(os.listdir(a.out)):
            m = re.match(r'frame_(\d+)\.rgb$', fn)
            if not m:
                continue
            n = int(m.group(1))
            got = open(os.path.join(a.out, fn), 'rb').read()
            best = None
            for k in (n, n - 1, n + 1):
                rp = os.path.join(a.ref, 'frame_%05d.rgb' % k)
                if not os.path.exists(rp):
                    continue
                ref = open(rp, 'rb').read()
                if len(ref) != len(got):
                    d = ('size %d vs %d' % (len(got) // 4, len(ref) // 4), 10 ** 9)
                else:
                    diff = sum(1 for i in range(0, len(got), 4) if got[i:i + 3] != ref[i:i + 3])
                    d = ('%d of %d pixels differ' % (diff, len(got) // 4), diff)
                if best is None or d[1] < best[1][1]:
                    best = (k, d)
            if best:
                print('  frame %d vs reference frame %d: %s' % (n, best[0], best[1][0]))
    return rc


if __name__ == '__main__':
    sys.exit(main())
