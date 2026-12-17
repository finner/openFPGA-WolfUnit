#!/usr/bin/env python3
"""Check an Analogue Pocket SD-card tree against the core-definition JSON rules.

    python3 src/tools/validate_pocket_json.py <sd_root> [Author.Core]

Rules from Analogue's core-definition-files docs (as summarised in the
analogue-pocket-dev skill, references/json-files.md and sd-packaging-assets.md):
magic, required files, string length limits, array limits, id ranges, hex
formatting, data-slot parameter rules, instance/preset cross references,
icon and platform image sizes. Exit status 1 on any error.
"""
import json
import os
import re
import sys

errors, warnings = [], []


def err(f, msg):
    errors.append('%s: %s' % (f, msg))


def warn(f, msg):
    warnings.append('%s: %s' % (f, msg))


def num(f, v, what, bits=32, signed=False):
    """APF numbers: int or '0x..' hex string (decimal strings tolerated with a warning)."""
    if isinstance(v, bool):
        err(f, '%s is a boolean, expected a number' % what)
        return None
    if isinstance(v, int):
        n = v
    elif isinstance(v, str):
        if re.fullmatch(r'0[xX][0-9a-fA-F]+', v):
            n = int(v, 16)
        elif re.fullmatch(r'-?[0-9]+', v):
            warn(f, '%s is a decimal string %r' % (what, v))
            n = int(v)
        else:
            err(f, '%s = %r is not a number / 0x hex string' % (what, v))
            return None
    else:
        err(f, '%s has type %s' % (what, type(v).__name__))
        return None
    lo = -(1 << (bits - 1)) if signed else 0
    hi = (1 << (bits - 1)) - 1 if signed else (1 << bits) - 1
    if not lo <= n <= hi:
        # cartridge_adapter -1 is the documented legacy value
        err(f, '%s = %d outside %d-bit range' % (what, n, bits))
    return n


def strlen(f, d, key, limit, required=True):
    if key not in d:
        if required:
            err(f, 'missing %s' % key)
        return None
    v = d[key]
    if not isinstance(v, str):
        err(f, '%s is not a string' % key)
        return None
    if len(v) > limit:
        err(f, '%s %r is %d chars (max %d)' % (key, v, len(v), limit))
    return v


def load(path, top, magic=True):
    f = os.path.relpath(path, ROOT)
    try:
        with open(path, encoding='utf-8') as fh:
            j = json.load(fh)
    except Exception as e:  # noqa
        err(f, 'not valid JSON: %s' % e)
        return f, None
    if not isinstance(j, dict) or list(j.keys()) != [top]:
        err(f, 'top level must be exactly {"%s": {...}}' % top)
        return f, None
    body = j[top]
    if magic and body.get('magic') != 'APF_VER_1':
        err(f, 'magic must be APF_VER_1')
    return f, body


def check_core(cdir, core_name):
    f, c = load(os.path.join(cdir, 'core.json'), 'core')
    if c is None:
        return None
    m = c.get('metadata', {})
    pids = m.get('platform_ids', [])
    if not isinstance(pids, list) or len(pids) > 4:
        err(f, 'platform_ids must be a list of <= 4')
    for p in pids:
        if not re.fullmatch(r'[a-z0-9_]{1,15}', p) or p.startswith('_'):
            err(f, 'platform id %r: lowercase a-z0-9_, <=15, not starting with _' % p)
    sn = strlen(f, m, 'shortname', 31)
    strlen(f, m, 'description', 63)
    au = strlen(f, m, 'author', 31)
    strlen(f, m, 'url', 63, required=False)
    ver = strlen(f, m, 'version', 31)
    if ver and not re.fullmatch(r'\d+\.\d+\.\d+([-+].*)?', ver):
        warn(f, 'version %r is not SemVer' % ver)
    dr = strlen(f, m, 'date_release', 10)
    if dr and not re.fullmatch(r'\d{4}-\d{2}-\d{2}', dr):
        err(f, 'date_release must be YYYY-MM-DD')
    if sn and au and '%s.%s' % (au, sn) != core_name:
        err(f, 'folder %s does not match author.shortname %s.%s' % (core_name, au, sn))
    fw = c.get('framework', {})
    if fw.get('target_product') != 'Analogue Pocket':
        err(f, 'target_product must be "Analogue Pocket"')
    if fw.get('version_required') not in ('1.1', '1.2', '2.0', '2.1', '2.3'):
        err(f, 'version_required %r not a known framework version' % fw.get('version_required'))
    if not isinstance(fw.get('sleep_supported'), bool):
        err(f, 'sleep_supported must be a boolean')
    dock = fw.get('dock', {})
    if dock.get('supported') is not True:
        err(f, 'dock.supported must be true')
    hw = fw.get('hardware', {})
    ca = hw.get('cartridge_adapter')
    if ca != -1:
        num(f, ca, 'cartridge_adapter')
    if 'chip32_vm' in fw:
        strlen(f, fw, 'chip32_vm', 15)
    cores = c.get('cores', [])
    if not 1 <= len(cores) <= 8:
        err(f, 'cores[] must hold 1-8 entries')
    ids = set()
    for k in cores:
        strlen(f, k, 'name', 15, required=False)
        fn = strlen(f, k, 'filename', 15)
        i = num(f, k.get('id'), 'cores.id', 16)
        if i in ids:
            err(f, 'duplicate core id %s' % i)
        ids.add(i)
        if fn and not fn.endswith('.rbf_r'):
            warn(f, 'bitstream %r does not end in .rbf_r' % fn)
        if fn and not os.path.exists(os.path.join(cdir, fn)):
            warn(f, 'bitstream %s not present (copy it in with reverse_rbf.py)' % fn)
    return {'platforms': pids, 'bitstreams': len(cores)}


PARAM_BITS_KNOWN = 0x03FF | (3 << 24)


def check_data(cdir):
    f, d = load(os.path.join(cdir, 'data.json'), 'data')
    if d is None:
        return []
    slots = d.get('data_slots', [])
    if len(slots) > 32:
        err(f, 'more than 32 data slots')
    ids, out = set(), []
    for pos, s in enumerate(slots):
        w = 'slot[%d]' % pos
        strlen(f, s, 'name', 15)
        i = num(f, s.get('id'), w + '.id', 16)
        if i in ids:
            err(f, 'duplicate slot id %s' % i)
        ids.add(i)
        p = num(f, s.get('parameters', 0), w + '.parameters') or 0
        if p & ~PARAM_BITS_KNOWN:
            warn(f, '%s parameters 0x%X has undocumented bits' % (w, p))
        if p & 0x10:
            if pos != 0:
                err(f, '%s: instance JSON bit 4 only valid in the first slot' % w)
            if not p & 0x2:
                err(f, '%s: instance JSON slot must also be core-specific (bit 1)' % w)
            if 'json' not in s.get('extensions', []):
                err(f, '%s: instance JSON slot needs extension json' % w)
        if not isinstance(s.get('required', False), bool):
            err(f, '%s.required must be boolean' % w)
        if not isinstance(s.get('nonvolatile', False), bool):
            err(f, '%s.nonvolatile must be boolean' % w)
        if s.get('nonvolatile') and p & 0x8:
            err(f, '%s: nonvolatile slot flagged read-only' % w)
        if s.get('nonvolatile') and not (s.get('size_maximum') or s.get('size_exact')):
            err(f, '%s: nonvolatile slot needs size_maximum/size_exact' % w)
        if s.get('nonvolatile'):
            sz = num(f, s.get('size_maximum') or s.get('size_exact'), w + '.size') or 0
            if sz >= 0x10000:
                warn(f, '%s: nonvolatile size >= 64 KB (KB-003)' % w)
            if 'size_exact' in s:
                warn(f, '%s: size_exact on a save refuses torn files with an error screen (KB-254)' % w)
        ext = s.get('extensions', [])
        if not isinstance(ext, list) or len(ext) > 4 or any(len(e) > 7 for e in ext):
            err(f, '%s: extensions must be <= 4 entries of <= 7 chars' % w)
        strlen(f, s, 'filename', 31, required=False)
        for k in ('size_exact', 'size_maximum'):
            if k in s:
                num(f, s[k], w + '.' + k)
        a = s.get('address')
        if a not in (None, ''):
            num(f, a, w + '.address')
        if a == '' and not p & 0x10:
            err(f, '%s: empty address on a slot that loads data' % w)
        if (p & 0x1) and (p & 0x10) == 0 and pos != 0:
            warn(f, '%s: user-reloadable (bit 0) adds a menu entry (KB-080)' % w)
        out.append({'pos': pos, 'id': i, 'params': p, 'slot': s})
    return out


def check_interact_body(f, d, reloadable):
    v = d.get('variables', [])
    if len(v) > 16:
        err(f, '%d variables (max 16 shown, KB-079)' % len(v))
    if len(v) + max(0, reloadable - 4) > 20:
        err(f, 'interact + reloadable slots exceed 20 menu entries')
    ids, addrs = set(), {}
    for x in v:
        w = 'var %r' % x.get('name')
        strlen(f, x, 'name', 23)
        i = num(f, x.get('id'), w + '.id', 16)
        if i in ids:
            err(f, 'duplicate variable id %s' % i)
        ids.add(i)
        t = x.get('type')
        if t not in ('radio', 'check', 'slider_u32', 'list', 'number_u32', 'action'):
            err(f, '%s: unknown type %r' % (w, t))
        if not isinstance(x.get('enabled'), bool):
            err(f, '%s: enabled must be boolean' % w)
        a = num(f, x.get('address'), w + '.address')
        if a is not None and t != 'radio':
            if a in addrs and 'mask' not in x and 'mask' not in addrs[a]:
                err(f, '%s shares address 0x%08X with %r without masks' % (w, a, addrs[a].get('name')))
            addrs[a] = x
        if a is not None and a >= 0xF8000000:
            err(f, '%s: address in the APF command space' % w)
        for k in ('value', 'value_off', 'defaultval', 'mask'):
            if k in x:
                num(f, x[k], '%s.%s' % (w, k))
        for k in ('persist', 'writeonly'):
            if k in x and not isinstance(x[k], bool):
                err(f, '%s: %s must be boolean' % (w, k))
        if t in ('check', 'radio') and 'defaultval' in x and num(f, x['defaultval'], w) not in (0, 1):
            err(f, '%s: defaultval must be 0 or 1' % w)
        if t == 'action' and 'value' not in x:
            err(f, '%s: action needs value' % w)
        if t == 'check' and 'value' not in x:
            err(f, '%s: check needs value' % w)
        if t == 'radio' and 'group' not in x:
            err(f, '%s: radio needs group' % w)
        if t == 'list':
            o = x.get('options', [])
            if not 1 <= len(o) <= 16:
                err(f, '%s: list needs 1-16 options (has %d)' % (w, len(o)))
            vals = []
            for op in o:
                strlen(f, op, 'name', 23)
                vals.append(num(f, op.get('value'), w + ' option'))
            if len(set(vals)) != len(vals):
                err(f, '%s: duplicate option values' % w)
            if 'defaultval' in x and num(f, x['defaultval'], w) not in vals:
                err(f, '%s: defaultval is not one of the option values' % w)
        if t == 'slider_u32':
            g = x.get('graphical', {})
            for k in ('min', 'max', 'adjust_small', 'adjust_large'):
                if k not in g:
                    err(f, '%s: graphical.%s missing' % (w, k))
    return ids


def check_input_body(f, d):
    c = d.get('controllers', [])
    if len(c) > 4:
        err(f, 'more than 4 controllers')
    keys = {'pad_btn_a', 'pad_btn_b', 'pad_btn_x', 'pad_btn_y', 'pad_trig_l', 'pad_trig_r',
            'pad_btn_start', 'pad_btn_select'}
    for n, ctl in enumerate(c):
        if ctl.get('type') != 'default':
            err(f, 'controller %d type must be "default"' % n)
        m = ctl.get('mappings', [])
        if len(m) > 8:
            err(f, 'controller %d has more than 8 mappings' % n)
        ids, used = set(), set()
        for x in m:
            strlen(f, x, 'name', 19)
            i = num(f, x.get('id'), 'mapping id', 16)
            if i in ids:
                err(f, 'controller %d duplicate mapping id %s' % (n, i))
            ids.add(i)
            if x.get('key') not in keys:
                err(f, 'unknown key %r' % x.get('key'))
            if x.get('key') in used:
                err(f, 'controller %d key %s mapped twice' % (n, x.get('key')))
            used.add(x.get('key'))


def check_video(cdir):
    f, v = load(os.path.join(cdir, 'video.json'), 'video')
    if v is None:
        return
    sm = v.get('scaler_modes', [])
    if not 1 <= len(sm) <= 8:
        err(f, 'scaler_modes must hold 1-8 entries')
    for i, s in enumerate(sm):
        wd = num(f, s.get('width'), 'width', 16)
        ht = num(f, s.get('height'), 'height', 16)
        if wd and not 16 <= wd <= 800:
            err(f, 'mode %d width %d outside 16-800' % (i, wd))
        if ht and not 16 <= ht <= 720:
            err(f, 'mode %d height %d outside 16-720' % (i, ht))
        for k in ('aspect_w', 'aspect_h'):
            n = num(f, s.get(k), k, 16)
            if not n:
                err(f, 'mode %d %s must be > 0' % (i, k))
        if s.get('rotation') not in (0, 90, 180, 270):
            err(f, 'mode %d rotation must be 0/90/180/270' % i)
        if s.get('mirror', 0) not in (0, 1, 2, 3):
            err(f, 'mode %d mirror must be 0-3' % i)
        if s.get('rotation') in (90, 270) and wd and wd > 720:
            err(f, 'mode %d rotated width > 720' % i)
    dm = v.get('display_modes', [])
    if len(dm) > 16:
        err(f, 'more than 16 display modes')
    known = {0x10, 0x20, 0x21, 0x22, 0x23, 0x30, 0x31, 0x32, 0x40, 0x41, 0x42, 0x51, 0x52, 0x61, 0x62,
             0x63, 0x71, 0x72, 0x81, 0x82, 0xE0, 0xE1}
    for x in dm:
        i = num(f, x.get('id'), 'display mode id', 16)
        if i not in known:
            err(f, 'unknown display mode 0x%X' % (i or 0))
        if i in (0x20, 0x21, 0x22, 0x23):
            warn(f, 'grayscale display modes need the 00B8 response')
    if 'defaults' in v and v['defaults'].get('sharpness', 0) not in (0, 1, 2, 3):
        err(f, 'defaults.sharpness must be 0-3')


def check_variants(cdir):
    f, v = load(os.path.join(cdir, 'variants.json'), 'variants')
    if v is not None and len(v.get('variant_list', [])) > 8:
        err(f, 'more than 8 variants')


def check_instance(path, slots, cdir, nbits):
    f, ins = load(path, 'instance')
    if ins is None:
        return None
    dp = ins.get('data_path', '')
    if len(dp) > 255 or '\\' in dp or '..' in dp:
        err(f, 'data_path must be <=255 chars, forward slashes, no ..')
    cs = ins.get('core_select') or ins.get('variant_select')
    if cs is not None:
        cid = num(f, cs.get('id'), 'core_select.id', 16)
        if cid is not None and cid >= nbits:
            err(f, 'core_select.id %d but only %d bitstreams' % (cid, nbits))
    ds = ins.get('data_slots', [])
    if len(ds) > 32:
        err(f, 'more than 32 data_slots')
    by_id = {s['id']: s for s in slots}
    files = []
    for s in ds:
        i = num(f, s.get('id'), 'slot id', 16)
        fn = strlen(f, s, 'filename', 255)
        if fn and ('..' in fn or '\\' in fn):
            err(f, 'filename %r: no .. or backslashes' % fn)
        if i not in by_id:
            err(f, 'slot id %s not in data.json' % i)
        elif fn:
            ext = by_id[i]['slot'].get('extensions', [])
            if ext and fn.rsplit('.', 1)[-1] not in ext:
                err(f, 'file %r does not match slot %s extensions %s' % (fn, i, ext))
        files.append((i, fn))
    mw = ins.get('memory_writes', [])
    if len(mw) > 16:
        err(f, '%d memory_writes (16 per instance at boot)' % len(mw))
    for x in mw:
        a = num(f, x.get('address'), 'memory_writes.address')
        num(f, x.get('data'), 'memory_writes.data')
        if a is not None and a >= 0xF8000000:
            warn(f, 'memory write into 0x%08X (APF command space)' % a)
        for s in slots:   # a write inside a slot's load window would be overwritten
            sa = s['slot'].get('address')
            if sa not in (None, '') and a is not None:
                try:
                    base = int(sa, 0) if isinstance(sa, str) else sa
                    size = s['slot'].get('size_maximum') or s['slot'].get('size_exact') or 0
                    size = int(size, 0) if isinstance(size, str) else size
                except ValueError:
                    continue   # already reported by check_data
                if base <= a < base + size:
                    err(f, 'memory write 0x%08X falls inside slot %s load range' % (a, s['id']))
    return files


def check_image(path, w, h):
    f = os.path.relpath(path, ROOT)
    if not os.path.exists(path):
        warn(f, 'missing')
        return
    n = os.path.getsize(path)
    if n != w * h * 2:
        err(f, 'size %d, expected %d (%dx%d x 16-bit)' % (n, w * h * 2, w, h))


def main():
    global ROOT
    ROOT = os.path.abspath(sys.argv[1])
    cores = os.listdir(os.path.join(ROOT, 'Cores'))
    if len(sys.argv) > 2:
        cores = [sys.argv[2]]
    for core_name in cores:
        cdir = os.path.join(ROOT, 'Cores', core_name)
        for fn in ('core', 'data', 'interact', 'input', 'video', 'audio', 'variants'):
            if not os.path.exists(os.path.join(cdir, fn + '.json')):
                err(core_name, 'missing %s.json' % fn)
        info = check_core(cdir, core_name) or {'platforms': [], 'bitstreams': 1}
        slots = check_data(cdir)
        reloadable = sum(1 for s in slots if s['params'] & 1)
        f, d = load(os.path.join(cdir, 'interact.json'), 'interact')
        if d is not None:
            check_interact_body(f, d, reloadable)
        f, d = load(os.path.join(cdir, 'input.json'), 'input')
        if d is not None:
            check_input_body(f, d)
        check_video(cdir)
        load(os.path.join(cdir, 'audio.json'), 'audio')
        check_variants(cdir)
        check_image(os.path.join(cdir, 'icon.bin'), 36, 36)
        it = os.path.join(cdir, 'info.txt')
        if os.path.exists(it) and len(open(it).read().splitlines()) > 32:
            err('info.txt', 'more than 32 lines')

        for plat in info['platforms']:
            pj = os.path.join(ROOT, 'Platforms', plat + '.json')
            f, p = load(pj, 'platform', magic=False) if os.path.exists(pj) else (plat, None)
            if p is None:
                err('Platforms/%s.json' % plat, 'missing or invalid')
            else:
                for k, lim in (('category', 31), ('name', 31), ('manufacturer', 31)):
                    strlen(f, p, k, lim)
                if not isinstance(p.get('year'), int):
                    err(f, 'year must be an integer')
            check_image(os.path.join(ROOT, 'Platforms', '_images', plat + '.bin'), 521, 165)

            # instances: core-specific instance slot -> Assets/<plat>/<core>/
            inst_slot = next((s for s in slots if s['params'] & 0x10), None)
            if inst_slot:
                adir = os.path.join(ROOT, 'Assets', plat, core_name)
                inst = sorted(x for x in os.listdir(adir) if x.endswith('.json')) if os.path.isdir(adir) else []
                if not inst:
                    warn(adir, 'no instance JSON files')
                for x in inst:
                    files = check_instance(os.path.join(adir, x), slots, cdir, info['bitstreams']) or []
                    for sid, fn in files:
                        s = next((s for s in slots if s['id'] == sid), None)
                        if s and s['slot'].get('nonvolatile'):
                            continue
                        if s and fn:
                            where = adir if s['params'] & 0x2 else os.path.join(ROOT, 'Assets', plat, 'common')
                            if not os.path.exists(os.path.join(where, fn)):
                                warn(os.path.relpath(os.path.join(where, fn), ROOT), 'not present (user supplies)')
                    for kind, top in (('Interact', 'interact'), ('Input', 'input')):
                        pp = os.path.join(ROOT, 'Presets', core_name, kind, plat, core_name, x)
                        if os.path.exists(pp):
                            f2, b = load(pp, top)
                            if b is not None:
                                if top == 'interact':
                                    check_interact_body(f2, b, reloadable)
                                else:
                                    check_input_body(f2, b)
                # presets without an instance are dead files
                for kind in ('Interact', 'Input'):
                    pd = os.path.join(ROOT, 'Presets', core_name, kind, plat, core_name)
                    if os.path.isdir(pd):
                        for x in os.listdir(pd):
                            if x not in inst:
                                err(os.path.relpath(os.path.join(pd, x), ROOT), 'preset has no matching instance')

    # file-name hygiene for FAT/exFAT
    for dp, _, fs in os.walk(ROOT):
        for x in fs:
            if re.search(r'[<>:"|?*\\]', x):
                err(os.path.relpath(os.path.join(dp, x), ROOT), 'character not allowed on FAT/exFAT')

    # summarise "not present" warnings
    np = [w for w in warnings if w.endswith('not present (user supplies)')]
    other = [w for w in warnings if w not in np]
    for w in other:
        print('WARN ', w)
    if np:
        print('WARN  %d user-supplied ROM files not present (expected in a release package)' % len(np))
    for e in errors:
        print('ERROR', e)
    print('%d errors, %d warnings' % (len(errors), len(warnings)))
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
