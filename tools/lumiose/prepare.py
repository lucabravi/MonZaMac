#!/usr/bin/env python3
"""Prepare local Lumiose libraries. Requires an existing compatible game/object cache: a source checkout's (--source:
build/za202, generated-202, extracted) or, in the app, the game code build kept by the start screen (--cache: its
.gamebuild, with --game, --include and --cc for the bundled headers and compiler).

No module, game bytes or generated output belongs in source control. This command never enables networking.
"""
from pathlib import Path
import argparse
import bisect
import concurrent.futures
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
from nso import Nso
from versions import GAME_PREFIX, PC_PLATFORMS, full_build_id, jump_tables, module_info, version_name
from commands import FROZEN, generator, tool

BASES = {'main': 0x7000000000, 'sdk': 0x7008000000, 'lumiose': 0x7006200000}
REVISION = 2  # raised when a fix changes what a preparation makes: versions made before are prepared again (setup_online.py)


def report(fraction, step, state='running', **extra):
    """One status line for a screen that runs this: `PROGRESS {json}` (state running/ready/error, fraction 0..1, the step).
    Always printed, one line, flushed; the human lines around it are not part of the protocol."""
    print('PROGRESS ' + json.dumps({'state': state, 'fraction': round(fraction, 4), 'step': step, **extra}), flush=True)


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def write_json(path, value):
    path = Path(path)
    tmp = path.with_suffix(path.suffix + '.tmp')
    tmp.write_text(json.dumps(value, indent=2) + '\n')
    tmp.replace(path)


def kept_objects(build):
    """The objects of the kept game code build. Its link list names them where they were built, a staging folder that
    setup then moved: only the part inside .gamebuild still holds."""
    return [build / p.split('/.gamebuild/', 1)[1] if '/.gamebuild/' in p else Path(p)
            for p in shlex.split((build / 'link.rsp').read_text())]


def valid_result(directory, key):
    try:
        m = json.loads((directory / 'ready.json').read_text())
        outputs = m['outputs']
        return (m['identity'] == key and isinstance(outputs, dict) and
                set(outputs) == {'subsdk9', 'lumiose.dylib', 'lasgame.dylib', 'lasgame.dylib.id'} and
                all(digest(directory / name) == value for name, value in outputs.items()))
    except (OSError, ValueError, KeyError, TypeError):
        return False


def stage_text(original, image, destination):
    """Keep original metadata/RO/data; only compile the captured executable text."""
    nso = Nso(original)
    if len(image) < len(nso.image):
        raise ValueError('Truncated module snapshot')
    raw = Path(original).read_bytes()
    payload = bytearray(raw[:0x100])
    flags = struct.unpack_from('<I', payload, 12)[0]
    struct.pack_into('<I', payload, 12, flags & ~7)
    for i in range(3):
        _, offset, size = struct.unpack_from('<III', raw, 0x10 + 16 * i)
        data = image[offset:offset + size] if i == 0 else nso.image[offset:offset + size]
        struct.pack_into('<I', payload, 0x10 + 16 * i, len(payload))
        struct.pack_into('<I', payload, 0x60 + 4 * i, size)
        payload[0xa0 + 32 * i:0xc0 + 32 * i] = hashlib.sha256(data).digest()
        payload.extend(data)
    Path(destination).write_bytes(payload)


def entries_from_capture(nso, image):
    lo, size = nso.text
    base = BASES['lumiose']
    entries = set()
    for off in range(0, len(image) - 7, 4):
        value = struct.unpack_from('<Q', image, off)[0]
        if base + lo <= value < base + lo + size and not value & 3:
            pos = value - base
            if image[pos:pos + 64] != nso.image[pos:pos + 64]:
                entries.add(pos)
    for off in range(lo, lo + size, 4):
        word = struct.unpack_from('<I', image, off)[0]
        if word == struct.unpack_from('<I', nso.image, off)[0] or word & 0x7c000000 != 0x14000000:
            continue
        imm = word & 0x3ffffff
        target = off + (imm - (1 << 26) if imm & (1 << 25) else imm) * 4
        if lo <= target < lo + size:
            entries.add(target)
    return entries


def branch_targets(image, base, text):
    lo, size = text
    for off in range(lo, lo + size, 4):
        word = struct.unpack_from('<I', image, off)[0]
        if word & 0x7c000000 == 0x14000000:
            imm = word & 0x3ffffff
            yield base + off + (imm - (1 << 26) if imm & (1 << 25) else imm) * 4


def displaced_returns(word, address):
    """Where the mod's copy of a game instruction it replaced with a hook can go back to: the next instruction and, for
    a branch, the branch's target. The module may jump there through a register (an address it keeps as data), which
    branch_targets does not see: each needs an entry of its own, or the jump finds no function (issue 320: a tbz)."""
    def signed(value, bits):
        return value - (1 << bits) if value & (1 << (bits - 1)) else value
    out = {address + 4}
    if word & 0x7c000000 == 0x14000000:    # b / bl
        out.add(address + signed(word & 0x3ffffff, 26) * 4)
    elif word & 0xff000010 == 0x54000000:  # b.cond
        out.add(address + signed(word >> 5 & 0x7ffff, 19) * 4)
    elif word & 0x7e000000 == 0x34000000:  # cbz / cbnz
        out.add(address + signed(word >> 5 & 0x7ffff, 19) * 4)
    elif word & 0x7e000000 == 0x36000000:  # tbz / tbnz
        out.add(address + signed(word >> 5 & 0x3fff, 14) * 4)
    return out


def print_launch(directory, runtime, game):
    print('Offline launch (network is opt-in):')
    print(shlex.join(['env', 'LUMIOSE_TEST_MODULE=' + str(directory / 'subsdk9'),
                      'LUMIOSE_TEST_LIBRARY=' + str(directory / 'lumiose.dylib'),
                      'LARECOMP_GAME_LIB=' + str(directory / 'lasgame.dylib'),
                      str(runtime), str(game), '--play']))


def branch_target(word, address):
    """Where a direct branch or call goes, or None for any other instruction."""
    if (word & 0x7c000000 != 0x14000000 and word & 0xff000010 != 0x54000000 and
            word & 0x7e000000 not in (0x34000000, 0x36000000)):
        return None
    others = displaced_returns(word, address) - {address + 4}
    return others.pop() if others else address + 4


def captured_changes(name, original, image, text, base, entries, module):
    """What the module changed in one of the game's binaries: [{entry, parent, target, hook}], in address order.

    Two kinds are known. A hook is a plain branch into the module (target: where in it). The other is code rewritten inside
    a function (mod 1.5.9 build 23): any instruction, target None unless it calls the module. The function is translated
    again from the changed image either way, so rewritten code only has to stay inside its function: a branch may go to
    that function, to the start of another one or into the module (`module`: its text's address range)."""
    changes, known = [], set(entries)
    for off in range(text[0], sum(text), 4):
        before = struct.unpack_from('<I', original, off)[0]
        word = struct.unpack_from('<I', image, off)[0]
        if before == word:
            continue
        address = base + off
        pos = bisect.bisect_right(entries, address) - 1
        if pos < 0:
            raise ValueError('Hook has no known original function')
        parent = entries[pos]
        end = entries[pos + 1] if pos + 1 < len(entries) else base + sum(text)
        target = branch_target(word, address)
        in_module = target is not None and module[0] <= target < module[1]
        if in_module and word & 0x7c000000 != 0x14000000:
            raise ValueError('Unsupported conditional hook in ' + name)
        if target is not None and not in_module and not parent <= target < end and target not in known:
            raise ValueError('Hook target is outside the module')
        changes.append(dict(entry=address, parent=parent, target=target if in_module else None,
                            hook=in_module and word >> 26 == 0x05))
    return changes


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--module', required=True, type=Path)
    ap.add_argument('--runtime', required=True, type=Path)
    ap.add_argument('--source', type=Path, default=ROOT, help='Checkout owning the compatible vanilla generated/object cache')
    ap.add_argument('--build', type=Path, default=Path('build/za202'), help='Relative to --source, or absolute')
    ap.add_argument('--generated', type=Path, default=Path('generated-202'), help='Relative to --source, or absolute')
    ap.add_argument('--out', type=Path, default=ROOT / 'build/lumiose-prepared')
    ap.add_argument('--jobs', type=int, default=min(os.cpu_count() or 1, 8))
    ap.add_argument('--timeout', type=float, default=60, help='Seconds allowed for offline initialization capture')
    ap.add_argument('--cc', default='clang', help='The C compiler command (in the app: "<zig> cc")')
    ap.add_argument('--cache', type=Path, help="The app's kept game code build (.gamebuild): its C, objects and link list")
    ap.add_argument('--game', type=Path, help='The game folder (exefs/...) with its game library; default <source>/extracted')
    ap.add_argument('--include', type=Path, help='The headers and C sources the module is built with (the app: '
                                                  'gamelib-src); default the checkout runtime/ and tools/')
    args = ap.parse_args()
    cc = shlex.split(args.cc)
    if not 1 <= args.jobs <= 64 or not 0 < args.timeout <= 600:
        ap.error('jobs must be 1..64 and capture timeout 0..600 seconds')
    source, runtime, module = args.source.resolve(), args.runtime.resolve(), args.module.resolve()
    if args.cache:  # the app's layout: one folder (generated C in main/ sdk/, objects, link.rsp, gamelib-flags/.id)
        build = generated = args.cache.resolve()
    else:
        build, generated = (source / args.build).resolve(), (source / args.generated).resolve()
    include = args.include.resolve() if args.include else ROOT / 'runtime'
    identity_source = include / 'identity.c' if args.include else ROOT / 'tools/lumiose/identity.c'
    entry_source = include / 'lumiose_test_entry.c' if args.include else ROOT / 'tools/lumiose_test_entry.c'
    out = args.out.resolve()
    nso = Nso(module)
    version, tables = version_name(nso.build_id), jump_tables(nso)
    if not tables:
        raise ValueError('This module build works differently: preparation needs a compatibility update')
    build_id = full_build_id(nso.build_id)  # (all 32 bytes, as the runtime compares them)
    game = args.game.resolve() if args.game else source / 'extracted'
    for name in ['main', 'sdk']:
        n = Nso(game / 'exefs' / name)
        if name == 'main' and not n.build_id.startswith(GAME_PREFIX):
            raise ValueError('Lumiose preparation requires the studied v2.0.2 game')
    if not runtime.is_file():
        raise ValueError('Runtime is missing; build the runtime first')
    if (not FROZEN and (out == ROOT or ROOT.is_relative_to(out))) or module.is_relative_to(out):
        raise ValueError('Output must not contain the checkout or the input module')
    flags = [f for f in shlex.split((build / 'gamelib-flags').read_text()) if f != '-Iruntime'] + ['-I' + str(include)]
    if '-O1' not in flags:
        raise ValueError('Expected the existing -O1 game cache')
    if args.cache and not (build / 'gamelib.id').is_file():
        raise ValueError('The game code build kept for online play is missing: build the game code again '
                         '(Game Files, Update game code)')
    if args.cache:
        # The kept build must be the one the game library in use was linked from (same generator id).
        generation = (build / 'gamelib.id').read_text().strip()
        if (game / 'lasgame.dylib.id').read_text().strip() != generation:
            raise ValueError('The kept game code build does not match the game code in use; build the game code again')
        objects = kept_objects(build)
        game_lib = game / 'lasgame.dylib'
        tools_digest = {'helper': digest(sys.executable) if FROZEN else digest(Path(__file__))}
        tools_digest.update({p.name: digest(p) for p in [identity_source, entry_source, *sorted(include.glob('*.h'))]})
    else:
        # Cache ownership: unchanged objects must have the same generator/headers as this runtime checkout.
        required = ['runtime/cpu.h', 'runtime/simd.h', 'runtime/simd_fp.h', 'runtime/gamelib.h',
                    'tools/gen.py', 'tools/lifter.py', 'tools/patches.py', 'tools/flagfuse.py',
                    'tools/analyze.py', 'tools/nso.py', 'tools/passes.py', 'tools/simd_c.py',
                    'tools/gamelib_entry.c', 'runtime/hle/hle_symbols.txt']
        for name in required:
            if (ROOT / name).read_bytes() != (source / name).read_bytes():
                raise ValueError('Vanilla object cache source differs: ' + name)
        generation = (build / 'lasgame.dylib.id').read_text().strip()
        objects = [p if p.is_absolute() else source / p for p in map(Path, shlex.split((build / 'lasgame.dylib.rsp').read_text()))]
        game_lib = build / 'lasgame.dylib'
        tools_digest = {str(p.relative_to(ROOT)): digest(p) for p in
                        [*(ROOT / n for n in required), *sorted(Path(__file__).parent.glob('*.py')),
                         identity_source, entry_source]}
    identity = {'revision': REVISION, 'module': digest(module), 'runtime': digest(runtime),
                'game': {n: digest(game / 'exefs' / n) for n in ['main', 'sdk']},
                'generation': generation, 'flags': [f for f in flags if not f.startswith('-I')],
                'compiler': subprocess.check_output([*cc, '--version'], text=True),
                'sources': tools_digest,
                'objects': [(p.name, p.stat().st_size, p.stat().st_mtime_ns) for p in objects]}
    key = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    out.mkdir(parents=True, exist_ok=True)
    if args.cache:  # (zig's cache, with the versions: not in the home folder)
        os.environ['ZIG_GLOBAL_CACHE_DIR'] = os.environ['ZIG_LOCAL_CACHE_DIR'] = str(out / '.zig-cache')
    final = out / (version + '-' + key[:16])
    with (out / '.prepare.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('Another preparation is already running in this output folder') from None
        if valid_result(final, key):
            print('Already prepared:', final)
            report(1.0, 'Already prepared', 'ready', dir=str(final))
            print_launch(final, runtime, game)
            return
        if final.exists():
            raise ValueError('Prepared output failed verification; choose another output directory')
        with tempfile.TemporaryDirectory(prefix='.preparing-', dir=out) as tmp:
            work = Path(tmp)
            log = (work / 'prepare.log').open('wb')
            def run(command, env=None):
                subprocess.run(command, cwd=work, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
            def compile_all(sources, target_dir, cflags):
                target_dir.mkdir(exist_ok=True)
                def compile_one(src):
                    obj = target_dir / (src.stem + '.o')
                    run([*cc, *cflags, '-c', str(src), '-o', str(obj)])
                    return obj
                with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
                    return list(pool.map(compile_one, sources))
            try:
                shutil.copy2(module, work / 'subsdk9')
                stage = work / 'stage'; stage.mkdir()
                shutil.copy2(module, stage / 'subsdk9')
                (stage / 'main').symlink_to(game / 'exefs/main')
                seeds = set()
                for off, count, fmt, start in tables:
                    seeds.update(start + value * 4 for value in struct.unpack_from('<' + str(count) + fmt, nso.image, off))
                gen_dir = work / 'module-gen'
                modflags = ['-O1', '-fno-strict-aliasing', '-Wno-return-type', '-Wno-unused-label',
                            '-fvisibility=hidden', '-I' + str(include), '-include', str(include / 'lumiose_cpu.h'),
                            '-DLUMIOSE_BUILD_ID="' + build_id + '"']
                def build_module():
                    if gen_dir.exists(): shutil.rmtree(gen_dir)
                    env = os.environ.copy()
                    env['LUMIOSE_TEST_ENTRIES_LUMIOSE'] = ','.join(hex(x) for x in sorted(seeds))
                    run([*generator(), 'lumiose', str(stage / 'subsdk9'), hex(BASES['lumiose']), str(gen_dir)], env)
                    objs = compile_all([*sorted(gen_dir.glob('*.c')), entry_source, identity_source],
                                       work / 'module-obj', modflags)
                    run([*cc, '-shared', '-Wl,-undefined,dynamic_lookup', '-o', str(work / 'lumiose.dylib'), *map(str, objs)])
                print('Preparing module bootstrap...', flush=True)
                report(0.02, 'Preparing the module')
                build_module()
                capture = work / 'capture'; capture.mkdir()
                data = work / 'data'; data.mkdir()
                (data / 'larecomp.ini').write_text('resolution=1x\nfps60=0\nframe_generation=0\nupscaler=bilinear\n'
                                                'game_smooth_anim=0\ngpu_overlap=0\nxfb_barrier=0\nprepare_shaders=0\n')
                env = {k: v for k, v in os.environ.items() if not k.startswith(('LARECOMP_', 'LUMIOSE_'))}
                env.update(LARECOMP_DATA_ROOT=str(data), LARECOMP_SAVE_DIR=str(work / 'save'),
                           LARECOMP_NO_LAUNCHER='1', LARECOMP_NO_UPDATE_CHECK='1', LARECOMP_HIDDEN='1',
                           LARECOMP_GAME_LIB=str(game_lib), LUMIOSE_TEST_MODULE=str(work / 'subsdk9'),
                           LUMIOSE_TEST_LIBRARY=str(work / 'lumiose.dylib'), LUMIOSE_TEST_DUMP=str(capture),
                           LUMIOSE_TEST_CAPTURE_ONLY='1')
                print('Capturing hooks offline...', flush=True)
                report(0.12, 'Starting the module once, offline')
                with (work / 'capture.log').open('wb') as capture_log:
                    process = subprocess.Popen([str(runtime), str(game), '--play'], cwd=work, env=env,
                                               stdout=capture_log, stderr=subprocess.STDOUT, start_new_session=True)
                    try:
                        if process.wait(timeout=args.timeout):
                            raise ValueError('Offline capture failed; see the retained failure log')
                    finally:
                        if process.poll() is None:
                            os.killpg(process.pid, signal.SIGTERM)
                            try:
                                process.wait(timeout=3)
                            except subprocess.TimeoutExpired:
                                os.killpg(process.pid, signal.SIGKILL); process.wait()
                info = module_info((work / 'capture.log').read_text(errors='replace'))
                if info and info[1] not in PC_PLATFORMS:
                    raise ValueError('This module is not the PC version of Lumiose Online')
                images = {name: (capture / (name + '.image')).read_bytes() for name in ['main', 'sdk', 'subsdk9']}
                stage_text(work / 'subsdk9', images['subsdk9'], stage / 'subsdk9')
                seeds |= entries_from_capture(nso, images['subsdk9'])
                patched = work / 'game'; patched.mkdir()
                hooks, scans, index = {}, {}, {}
                mod_targets = list(branch_targets(images['subsdk9'], BASES['lumiose'], nso.text))
                for name in ['main', 'sdk']:
                    base = BASES[name]; original = Nso(game / 'exefs' / name)
                    known = {int(x, 16) for x in re.findall(r'void f_([0-9a-f]+)\(Cpu \*c\);',
                              (generated / name / (name + '_table.c')).read_text())}
                    ordered = sorted(known); displaced = set()
                    image = images[name]
                    if len(image) < len(original.image):
                        raise ValueError('Truncated ' + name + ' snapshot')
                    changes = captured_changes(name, original.image, image, original.text, base, ordered,
                                               (BASES['lumiose'], BASES['lumiose'] + sum(nso.text)))
                    for change in changes:
                        if change['target'] is None: continue
                        seeds.add(change['target'] - BASES['lumiose'])
                        if change['hook']: displaced |= displaced_returns(
                            struct.unpack_from('<I', original.image, change['entry'] - base)[0], change['entry'])
                    if not changes: raise ValueError('No captured hooks installed in ' + name)
                    returns = {v for v in [*mod_targets, *displaced] if base + original.text[0] <= v < base + sum(original.text) and v not in known}
                    hooks[name] = changes
                    scans[name] = {'new_entry_candidates': [hex(x) for x in sorted(returns)]}
                    chunks = []
                    for file in sorted((generated / name).glob('*.c')):
                        addresses = [int(x, 16) for x in re.findall(r'^void f_([0-9a-f]+)\(Cpu \*c\) \{', file.read_text(), re.M)]
                        if addresses: chunks.append([min(addresses), str(file)])
                    index[name] = {'chunks': sorted(chunks)}
                write_json(patched / 'hooks.json', hooks); write_json(patched / 'scan.json', scans)
                write_json(patched / 'source-index.json', index)
                print('Translating captured module and patched game...', flush=True)
                report(0.22, 'Translating the module and the patched game code')
                build_module()
                (patched / 'objects.txt').write_text(''.join(str(p) + '\n' for p in objects))
                run([*tool('prepare_game'), '--game', str(game), '--build', str(build), '--objects', str(patched / 'objects.txt'),
                     '--generated', str(generated), '--capture', str(capture), '--module-table', str(gen_dir / 'lumiose_table.c'),
                     '--out', str(patched)])
                m = json.loads((patched / 'manifest.json').read_text())
                pairs = [(Path(a), Path(b)) for a, b in m['compile']]
                done = [0]; count_lock = threading.Lock()
                report(0.32, f'Compiling {len(pairs)} changed game files' if pairs else 'Nothing to compile')
                def compile_game(item):
                    src, obj = item; obj.parent.mkdir(exist_ok=True, parents=True)
                    run([*cc, *flags, '-c', str(src), '-o', str(obj)])
                    with count_lock:
                        done[0] += 1
                        if done[0] == len(pairs) or done[0] % max(1, len(pairs) // 40) == 0:
                            report(0.32 + 0.60 * done[0] / len(pairs), f'Compiled {done[0]} of {len(pairs)} game files')
                with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
                    list(pool.map(compile_game, pairs))
                report(0.94, 'Linking')
                id_obj = compile_all([identity_source], work / 'identity-obj',
                                     ['-O1', '-I' + str(include), '-DLUMIOSE_BUILD_ID="' + build_id + '"'])
                rsp = work / 'link.rsp'; rsp.write_text('\n'.join(shlex.quote(x) for x in [*m['objects'], *map(str, id_obj)]))
                run([*cc, '-shared', '-Wl,-undefined,dynamic_lookup', '-o', str(work / 'lasgame.dylib'), '@' + str(rsp)])
                (work / 'lasgame.dylib.id').write_text(generation + '\n')
                log.close()
                result = {'identity': key, 'module_build': build_id, 'version': version,
                          'inputs': identity, 'compiled': len(pairs), 'reused': m['reuse_count'],
                          'outputs': {name: digest(work / name) for name in
                                      ['subsdk9', 'lumiose.dylib', 'lasgame.dylib', 'lasgame.dylib.id']}}
                # Keep diagnostics private, but do not retain snapshots/generated C in the completed version.
                for name in ['stage', 'module-gen', 'module-obj', 'capture', 'data', 'save', 'game', 'identity-obj']:
                    shutil.rmtree(work / name, ignore_errors=True)
                rsp.unlink()
                write_json(work / 'ready.json', result)
                work.rename(final)
            except BaseException:
                log.close()
                for name in ['prepare.log', 'capture.log']:
                    if (work / name).exists(): shutil.copy2(work / name, out / ('failed-' + name))
                raise
    print('Prepared:', final)
    report(1.0, 'Prepared', 'ready', dir=str(final))
    print_launch(final, runtime, game)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        report(0.0, 'Preparation failed', 'error', message=str(error))
        raise SystemExit(str(error))
