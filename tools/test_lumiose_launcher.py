"""Run the asset-free launcher revision test."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="monzamac-launcher-test-") as tmp:
    exe = Path(tmp) / "launcher"
    subprocess.run([*shlex.split(os.environ.get("CC", "clang")), "-std=gnu11", "-O1", "-g", "-UNDEBUG",
                    "-Wno-format", "-Wl,-dead_strip", "-Iruntime", *shlex.split(os.environ.get("TEST_CFLAGS", "")),
                    "tools/test_lumiose_launcher.c", "-o", str(exe)], cwd=ROOT, check=True)
    subprocess.run([str(exe)], cwd=ROOT, timeout=15, check=True)
