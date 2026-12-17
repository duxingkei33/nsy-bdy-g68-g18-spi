#!/usr/bin/env python3
"""Regression cases for literal bootcmd insertion and post-Kconfig checking."""
import subprocess
import sys
import tempfile
from pathlib import Path

tool = Path(__file__).with_name("set-bootcommand.py")

with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    config, script = temp / ".config", temp / "bootcmd.txt"
    script.write_text('echo "old"; check A && check B; echo \\n\n', encoding="utf-8")

    def run(mode, expected=True):
        result = subprocess.run([sys.executable, str(tool), mode, str(config), str(script)],
                                capture_output=True)
        if (result.returncode == 0) != expected:
            raise SystemExit(result.stderr.decode() or "Expected failure did not occur")

    for original in ('CONFIG_BOOTCOMMAND="OLD"\n', '# CONFIG_BOOTCOMMAND is not set\n',
                     'CONFIG_TEST=y\n'):
        config.write_text(original, encoding="utf-8")
        run("write")
        run("check")
        if config.read_text().count("CONFIG_BOOTCOMMAND=") != 1:
            raise SystemExit("Expected exactly one definition")
    config.write_text('CONFIG_BOOTCOMMAND="OLD"\nCONFIG_BOOTCOMMAND="OLD2"\n')
    run("write", False)
    run("check", False)
    config.write_text('CONFIG_BOOTCOMMAND="wrong"\n')
    run("check", False)
    config.write_text('CONFIG_BOOTCOMMAND="broken\n')
    run("check", False)

print("PASS: literal &&, quotes and backslashes; replaced/missing/disabled and corrupt definitions")
