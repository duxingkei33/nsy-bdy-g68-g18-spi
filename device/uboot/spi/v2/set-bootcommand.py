#!/usr/bin/env python3
"""Set or verify one Kconfig string without passing it through sed."""
import argparse
import json
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("write", "check"))
    parser.add_argument("config", type=Path)
    parser.add_argument("script", type=Path)
    args = parser.parse_args()

    script = " ".join(args.script.read_text(encoding="utf-8").splitlines()).strip()
    if not script or any(not 32 <= ord(char) <= 126 for char in script):
        parser.exit(1, "SPI boot command must be non-empty printable ASCII\n")
    literal = json.dumps(script)
    cfg = args.config.read_text(encoding="utf-8").splitlines()
    definition = re.compile(r"^(?:CONFIG_BOOTCOMMAND=.*|# CONFIG_BOOTCOMMAND is not set)$")
    indices = [i for i, line in enumerate(cfg) if definition.fullmatch(line)]
    if len(indices) > 1:
        parser.exit(1, "Multiple CONFIG_BOOTCOMMAND definitions; refusing ambiguous configuration\n")

    if args.mode == "write":
        new = "CONFIG_BOOTCOMMAND=" + literal
        if indices:
            cfg[indices[0]] = new
        else:
            cfg.append(new)
        args.config.write_text("\n".join(cfg) + "\n", encoding="utf-8")
        return

    if not indices or not cfg[indices[0]].startswith("CONFIG_BOOTCOMMAND="):
        parser.exit(1, "CONFIG_BOOTCOMMAND missing after olddefconfig\n")
    try:
        actual = json.loads(cfg[indices[0]].split("=", 1)[1])
    except ValueError as exc:
        parser.exit(1, f"CONFIG_BOOTCOMMAND malformed after olddefconfig: {exc}\n")
    if actual != script:
        parser.exit(1, "CONFIG_BOOTCOMMAND differs from bootcmd.txt after olddefconfig\n")


if __name__ == "__main__":
    main()
