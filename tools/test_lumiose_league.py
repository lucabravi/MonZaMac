"""tools/lumiose/league.py and runtime/lumiose_league.c, with made-up files (no game or mod data)."""
import hashlib
import json
import os
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/lumiose'))
import league  # noqa: E402

sha = lambda b: hashlib.sha256(b).hexdigest()


def package(files):
    """{path: (source, [(new, start, count)])} -> (delta bytes, results)"""
    head, body, results = {}, b'', {}
    for name, (source, ops) in files.items():
        raw = b''.join(struct.pack('<III', len(n), s, c) + n for n, s, c in ops)
        results[name] = b''.join(n + source[s:s + c] for n, s, c in ops)
        head[name] = [sha(source), sha(results[name]), len(body), len(raw), len(results[name])]
        body += raw
    return zlib.compress(json.dumps(head).encode() + b'\n' + body), results


class LeagueTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.sources = {'a/one.bin': b'0123456789', 'b.bin': b'abcdef'}
        self.delta, self.results = package({'a/one.bin': (self.sources['a/one.bin'], [(b'XY', 2, 3), (b'', 0, 1)]),
                                            'b.bin': (self.sources['b.bin'], [(b'new', 0, 0)])})
        self.files, self.body = league.read_delta(self.delta, sha(self.delta))

    def test_makes_all_files_and_notices_a_changed_one(self):
        self.assertEqual(self.results['a/one.bin'], b'XY2340')
        target = self.dir / 'league/romfs'
        league.make(target, self.files, self.body, self.sources)
        self.assertEqual((target / 'a/one.bin').read_bytes(), b'XY2340')
        self.assertTrue(league.complete(target, self.files))
        (target / 'b.bin').write_bytes(b'NEW')
        self.assertFalse(league.complete(target, self.files))
        league.make(target, self.files, self.body, self.sources)
        (target / 'more').write_bytes(b'')
        self.assertFalse(league.complete(target, self.files))

    def test_other_game_files_make_nothing(self):
        target = self.dir / 'league/romfs'
        for sources in ({**self.sources, 'b.bin': b'other!'}, {'b.bin': self.sources['b.bin']}):
            with self.assertRaises(ValueError): league.make(target, self.files, self.body, sources)
            self.assertFalse(target.exists())

    def test_refuses_another_package_and_paths_outside(self):
        with self.assertRaises(ValueError): league.read_delta(self.delta)
        for name in ('../x', '/x', 'a//x', 'a/.x', 'a\\x'):
            delta, _ = package({name: (b'', [(b'n', 0, 0)])})
            with self.assertRaises(ValueError): league.read_delta(delta, sha(delta))

    def test_operations_stay_inside_their_data(self):
        for ops in (struct.pack('<III', 9, 0, 0), struct.pack('<III', 0, 8, 3), b'short'):
            with self.assertRaises(ValueError): league.apply(b'0123456789', ops, 3)

    def test_a_version_without_the_league_keeps_none(self):
        version = self.dir / 'build-1'; (version / 'league/romfs').mkdir(parents=True)
        self.assertFalse(league.prepare(version, self.dir, self.dir))  # (no package)
        self.assertFalse((version / 'league').exists())
        (version / 'league/romfs').mkdir(parents=True)
        (self.dir / league.DELTA).write_bytes(b'not the package')
        with patch.object(league, 'wanted', return_value=True), self.assertRaises(ValueError):
            league.prepare(version, self.dir, self.dir)
        self.assertFalse((version / 'league').exists())

    def test_trainer_levels_follow_the_team(self):
        code = (ROOT / 'runtime/lumiose_league.c').read_text()
        levels = [tuple(map(int, m)) for m in re.findall(r'\{(\d+), (\d+), ([01])\}', code)]
        self.assertEqual(len(levels), 40)
        module = self.dir / 'v 1/subsdk9'
        teams = 'world/ik_data/trainer/trdata/trdata_array.bin'
        source = self.dir / 'v 1/league/romfs' / teams; source.parent.mkdir(parents=True)
        table = bytearray(20000)
        for at, above, _ in levels: table[at] = 22 + above
        source.write_bytes(table)
        main = self.dir / 'main.c'
        main.write_text('#include "lumiose_league.h"\n#include <stdio.h>\n#include <stdlib.h>\nint main(int n, char **v) {'
                        'char t[1100], f[1100]; const char *why; bool ok = lumiose_league_layers(v[1], atoi(v[2]), t, f, &why);'
                        'printf("%d|%s|%s", ok, ok ? t : "", why ? why : ""); return 0; }')
        exe = self.dir / 'levels'
        subprocess.run([*shlex.split(os.environ.get('CC', 'clang')), '-std=gnu11', '-Wall', '-Werror', '-I' + str(ROOT / 'runtime'),
                        str(main), str(ROOT / 'runtime/lumiose_league.c'), '-o', str(exe)], check=True)
        run = lambda level: subprocess.run([str(exe), str(module), str(level)], capture_output=True, text=True, check=True).stdout.split('|')
        for level in (1, 50, 100):
            ok, team, _ = run(level)
            self.assertEqual(ok, '1')
            got = (Path(team) / teams).read_bytes()
            want = bytearray(table)
            for at, above, mate in levels: want[at] = min(100 - mate, max(10 - mate, level + above))
            self.assertEqual(got, bytes(want))
        self.assertEqual(run(0)[::2], ['0', 'off until the save has a team'])
        table[levels[0][0]] = 1; source.write_bytes(table)  # another table: not guessed at
        self.assertEqual(run(50)[0], '0')


if __name__ == '__main__': unittest.main()
