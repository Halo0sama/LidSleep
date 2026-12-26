#!/usr/bin/python3
"""Install local, dependency-free DSH profile overlays. No pnpm/network required."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile

BASE = Path(__file__).resolve().parent
HOME = Path(os.environ.get("DSH_HOME") or Path.home() / ".dsh")
SUPPORT = Path.home() / "Library/Application Support/LidSleep"
FILES = ["agent-activity.py", "bridge.mjs", "deepseek.mjs"]
# A fresh import URL on upgrades prevents reuse of an old ESM module in a live host.
VERSION = hashlib.sha256(b"\0".join((BASE / file).read_bytes() for file in FILES)).hexdigest()[:12]
PLUGIN = SUPPORT / "plugins/dsh-lidsleep" / VERSION
BEGIN = "# BEGIN LidSleep managed plugin"
END = "# END LidSleep managed plugin"
DISABLE = "  disabled: true  # LidSleep replaces Night Owl"


def overlay(text, remove):
    if text.count(BEGIN) != text.count(END) or text.count(BEGIN) > 1:
        raise ValueError("Incomplete or duplicate LidSleep block")
    if BEGIN in text:
        before, rest = text.split(BEGIN)
        text = before + rest.split(END, 1)[1].lstrip("\n")
    text = text.replace(DISABLE + "\n", "")
    if remove:
        if not any(line.strip() and not line.lstrip().startswith("#") for line in text.splitlines()):
            text += "[]\n"
        return text
    if re.search(r"(?m)^\s*- id: ['\"]?lidsleep['\"]?\s*$", text):
        raise ValueError("An unmanaged LidSleep entry already exists")
    text = re.sub(r"(?m)^\[\][ \t]*$", "", text).rstrip()
    if text and not text.startswith(("#", "-")):
        raise ValueError("Expected a YAML block sequence")
    # Preserve the previous plugin's settings and restore them on removal.
    def disable(match):
        block = match.group()
        if re.search(r"(?m)^  disabled: false", block):
            raise ValueError("Disable Night Owl before enabling LidSleep")
        if re.search(r"(?m)^  disabled:", block):
            return block
        return block.rstrip() + "\n" + DISABLE + "\n"
    text = re.sub(r"(?m)^- id: nightowl\n(?:[ \t]+[^\n]*\n?)*", disable, text)
    name = json.dumps(str(PLUGIN / "deepseek.mjs"), ensure_ascii=False)
    return f"{text.rstrip()}\n{BEGIN}\n- insert:\n    - id: lidsleep-{VERSION}\n      name: {name}\n{END}\n"


def write(path, data, mode):
    if path.exists() and path.read_bytes() == data:
        return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(data)
    tmp = Path(out.name)
    try:
        tmp.chmod(mode)
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def install(profiles, remove):
    changes = {}
    for profile in profiles:
        if not re.fullmatch(r"[\w-]+", profile):
            raise ValueError("Invalid profile name")
        directory = HOME / "profiles" / profile
        path = directory / "cordis.patch.yml"
        bundles = json.loads((directory / "package.json").read_text())["dsh"]["profile"]["bundles"]
        if not remove and "dsh-lidsleep" in bundles:
            raise ValueError("Already installed via DSH bundle")
        old = path.read_text()
        if remove and BEGIN not in old:
            continue
        new = overlay(old, remove)
        if old != new:
            changes[path] = new
    if not remove:
        PLUGIN.mkdir(parents=True, exist_ok=True)
        for file in FILES:
            write(PLUGIN / file, (BASE / file).read_bytes(), 0o700)
    if changes:
        backups = SUPPORT / "config-backups"
        backups.mkdir(mode=0o700, parents=True, exist_ok=True)
        backup = Path(tempfile.mkdtemp(prefix="deepseek-", dir=backups))
        for path in changes:
            shutil.copy2(path, backup / (path.parent.name + ".yml"))
        print("Backup:", backup)
        for path, new in changes.items():
            write(path, new.encode(), path.stat().st_mode & 0o777)
            print("Updated:", path)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--remove", action="store_true")
    parser.add_argument("profiles", nargs="+")
    args = parser.parse_args()
    install(args.profiles, args.remove)
