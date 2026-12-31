"""The Gym League files of a Lumiose Online version (mod 1.5.9 build 23): 76 of the game's own files as the mod needs them.

The mod's team publishes only the differences, one file (league.v1.delta). The results are made here, on the player's Mac,
from the player's own 2.0.2 game: each source and each result is checked by SHA-256. They go inside the prepared version
that needs them (<version>/league/romfs), so another version never sees them, and the runtime serves them for that version
only (runtime/lumiose_league.c). Nothing here is downloaded: a version prepared without league.v1.delta plays without them.
"""
import hashlib
import json
import mmap
import os
import shutil
import struct
import sys
import tempfile
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent), str(HERE.parent / 'za')]
from nso import Nso  # noqa: E402
from trinity import FB, Oodle  # noqa: E402

DELTA = 'league.v1.delta'
DELTA_SHA256 = '81c78a8fc341609c3383f6138d0248f237ac07f027c58222adaf2ff7d664d761'
MARK = b'Gym League unavailable'  # a text of the modules that have the Gym League
MAX_BODY, MAX_FILE = 64 << 20, 16 << 20


def wanted(module):
    """Whether this module (a subsdk9 file) uses the Gym League files."""
    return MARK in bytes(Nso(module).image)


def read_delta(data, sha256=DELTA_SHA256):
    """({path: (source SHA-256, result SHA-256, start, length, result size)}, the operations of all of them)."""
    if hashlib.sha256(data).hexdigest() != sha256:
        raise ValueError('the Gym League package is not the one the mod was made with')
    unpacker = zlib.decompressobj()
    raw = unpacker.decompress(data, MAX_BODY)
    if not unpacker.eof:
        raise ValueError('the Gym League package is damaged')
    header, _, body = raw.partition(b'\n')
    files = {}
    for name, (before, after, start, length, size) in json.loads(header).items():
        parts = name.split('/')
        if name.startswith('/') or '\\' in name or any(p in ('', '.', '..') or p.startswith('.') for p in parts):
            raise ValueError('the Gym League package names a file outside its folder')
        if min(start, length) < 0 or start + length > len(body) or not 0 < size <= MAX_FILE:
            raise ValueError('the Gym League package is damaged')
        files[name] = (before, after, start, length, size)
    return files, body


def apply(source, ops, size):
    """One result: a run of (new bytes, then a span of the source)."""
    out, pos = bytearray(), 0
    while pos < len(ops):
        if pos + 12 > len(ops):
            raise ValueError('the Gym League package is damaged')
        new, start, count = struct.unpack_from('<III', ops, pos)
        pos += 12
        if pos + new > len(ops) or start + count > len(source) or len(out) + new + count > size:
            raise ValueError('the Gym League package is damaged')
        out += ops[pos:pos + new]
        out += source[start:start + count]
        pos += new
    if len(out) != size:
        raise ValueError('the Gym League package is damaged')
    return bytes(out)


def path_hash(path):
    """The game's own hash of a path in its packs (FNV-1a 64 with its own start value)."""
    x = 0xcbf29ce484222645
    for c in path.encode():
        x = ((x ^ c) * 0x100000001b3) & 0xffffffffffffffff
    return x


def packs(image):
    """arc/data.trpfs inside a RomFS image."""
    h = struct.unpack_from('<10Q', image, 0)
    pos, end = h[7], h[7] + h[8]
    while pos + 0x20 <= end:
        _, _, off, size, _, n = struct.unpack_from('<IIQQII', image, pos)
        if bytes(image[pos + 0x20:pos + 0x20 + n]) == b'data.trpfs':
            return image[h[9] + off:h[9] + off + size]
        pos += 0x20 + ((n + 3) & ~3)
    raise ValueError('no arc/data.trpfs in the game')


def originals(pack, names, oodle):
    """{path: bytes} of these files, out of the game's packs."""
    if bytes(pack[:8]) != b'ONEPACK\0':
        raise ValueError('the game files are not the expected ones')
    left, found = {path_hash(n): n for n in names}, {}
    fb = FB(pack)
    root = fb.u64(8)
    count, offsets = fb.vec(fb.table(root + fb.u32(root))[1])
    for i in range(count):
        at = fb.u64(offsets + 8 * i)
        table = fb.table(at + fb.u32(at))
        n, hashes = fb.vec(table[0])
        here = [(j, left[x]) for j, x in enumerate(struct.unpack_from('<%dQ' % n, pack, hashes)) if x in left]
        if not here:
            continue
        _, files = fb.vec(table[1])
        for j, name in here:
            e = files + 4 * j
            t = fb.table(e + fb.u32(e))
            size = fb.u64(t[3]) if len(t) > 3 and t[3] else 0
            if size > MAX_FILE:
                raise ValueError('the game files are not the expected ones')
            length, data = fb.vec(t[4])
            found[name] = oodle.unpack(pack[t[1]] if t[1] else 0xff, size, pack[data:data + length])
            left.pop(path_hash(name), None)
        if not left:
            break
    return found


def decoder():
    """The app's Oodle decoder (tools/shader_decode), next to the button icons' helper, or the checkout's build."""
    places = [Path(sys.executable).parent.parent / 'zaprompts/_internal'] if getattr(sys, 'frozen', False) else []
    places += [HERE.parents[1] / 'build/shader-decode/release']
    for place in places:
        if (place / 'libmonzamac_ooz.dylib').is_file():
            return Oodle(str(place / 'libmonzamac_ooz.dylib'))
    raise ValueError('the decoder for the game files is missing')


def complete(folder, files):
    """Whether the folder holds exactly these files, unchanged."""
    have = {}
    for at, dirs, names in os.walk(folder):
        if any(os.path.islink(os.path.join(at, n)) for n in dirs + names):
            return False
        for n in names:
            path = os.path.join(at, n)
            have[os.path.relpath(path, folder)] = path
    if set(have) != set(files):
        return False
    for name, (_, after, _, _, size) in files.items():
        if os.path.getsize(have[name]) != size or hashlib.sha256(Path(have[name]).read_bytes()).hexdigest() != after:
            return False
    return True


def make(target, files, body, sources):
    """Write the results into `target`, all of them or none."""
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.making-', dir=target.parent) as tmp:
        root = Path(tmp) / 'romfs'
        for name, (before, after, start, length, size) in files.items():
            source = sources.get(name)
            if source is None or hashlib.sha256(source).hexdigest() != before:
                raise ValueError('the Gym League needs the original 2.0.2 game files')
            result = apply(source, body[start:start + length], size)
            if hashlib.sha256(result).hexdigest() != after:
                raise ValueError('the Gym League files did not come out as expected')
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(result)
        if target.exists():
            shutil.rmtree(target)
        root.rename(target)


def prepare(directory, game, downloads):
    """Give a prepared version its Gym League files, checked on every start. True: they are there. False: this version has
    no use for them, or the package is not there. ValueError or OSError: they could not be made (none are left behind)."""
    directory, package = Path(directory), Path(downloads) / DELTA
    target = directory / 'league/romfs'
    if not package.is_file() or not wanted(directory / 'subsdk9'):
        shutil.rmtree(directory / 'league', ignore_errors=True)
        return False
    try:
        files, body = read_delta(package.read_bytes())
        if target.is_dir() and complete(target, files):
            return True
        with (Path(game) / 'romfs.bin').open('rb') as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
            image = memoryview(m)
            pack = packs(image)
            try:
                make(target, files, body, originals(pack, files, decoder()))
            finally:
                pack.release()
                image.release()
        return True
    except (ValueError, OSError, struct.error, zlib.error, TypeError, IndexError) as e:
        shutil.rmtree(directory / 'league', ignore_errors=True)
        raise ValueError(str(e)) from None
