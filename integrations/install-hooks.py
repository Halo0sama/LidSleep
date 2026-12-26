#!/usr/bin/python3
"""Install locally scoped task hooks without replacing existing harness configuration."""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import tempfile

HOME = Path.home()
SUPPORT = HOME / "Library" / "Application Support" / "LidSleep"
HELPER = SUPPORT / "agent-activity.py"
ANTIGRAVITY_GROUP = "lidsleep-task-awake"
HANA_LABEL = "com.halo.lidsleep.hana-activity"

CONFIGS = {
    "zcode": (".zcode/cli/config.json", {"UserPromptSubmit": "start", "Stop": "stop"}),
    "qoder-cn": (".qoder-cn/settings.json", {"UserPromptSubmit": "start", "Stop": "stop", "SessionEnd": "end"}),
    "antigravity": (".gemini/config/hooks.json", {"PreInvocation": "start", "Stop": "stop"}),
    "codex": (".codex/hooks.json", {"UserPromptSubmit": "start", "Stop": "stop", "Interrupt": "stop", "SessionEnd": "end"}),
}


def handler(harness, action, event):
    args = [str(HELPER), harness, action]
    if harness == "zcode":
        return {"type": "process", "command": "/usr/bin/python3", "args": args, "timeoutMs": 3000}
    return {
        "type": "command",
        "command": " ".join(shlex.quote(arg) for arg in ["/usr/bin/python3", *args]),
        "timeout": 1 if event in {"Interrupt", "SessionEnd"} else 3,
    }


def updated_config(harness, data, events):
    if harness == "antigravity":
        group = data.setdefault(ANTIGRAVITY_GROUP, {})
        for event, action in events.items():
            entry = handler(harness, action, event)
            entries = group.setdefault(event, [])
            if entry not in entries:
                entries.append(entry)
        return data

    hooks = data.setdefault("hooks", {})
    if harness == "zcode":
        hooks["enabled"] = True
        hooks = hooks.setdefault("events", {})
    for event, action in events.items():
        entry = {"hooks": [handler(harness, action, event)]}
        groups = hooks.setdefault(event, [])
        if entry not in groups:
            groups.append(entry)
    return data


def replace_file(path, text, mode):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as temporary:
        staging = Path(temporary.name)
        try:
            temporary.write(text)
            temporary.flush()
            staging.chmod(mode)
            staging.replace(path)
        finally:
            staging.unlink(missing_ok=True)


def install_hana_observer(helper_updated):
    path = HOME / "Library" / "LaunchAgents" / f"{HANA_LABEL}.plist"
    manifest = plistlib.dumps({
        "Label": HANA_LABEL,
        "ProgramArguments": ["/usr/bin/python3", str(HELPER), "observe-hana"],
        "KeepAlive": True,
        "ProcessType": "Background",
    }).decode("utf-8")
    domain = f"gui/{os.getuid()}"
    service = f"{domain}/{HANA_LABEL}"
    loaded = subprocess.run(
        ["/bin/launchctl", "print", service], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0
    if not path.exists() or path.read_text(encoding="utf-8") != manifest:
        if loaded:
            subprocess.run(["/bin/launchctl", "bootout", service], check=True)
            loaded = False
        replace_file(path, manifest, 0o600)
    if not loaded:
        subprocess.run(["/bin/launchctl", "bootstrap", domain, str(path)], check=True)
    elif helper_updated:
        subprocess.run(["/bin/launchctl", "kickstart", "-k", service], check=True)
    print(f"Installed HanaAgent activity observer in {path}")


def install(harnesses):
    SUPPORT.mkdir(parents=True, exist_ok=True)
    changes = []
    for harness in harnesses:
        if harness == "hana":
            continue
        relative, events = CONFIGS[harness]
        path = HOME / relative
        old_data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
        new_data = updated_config(harness, json.loads(json.dumps(old_data)), events)
        if old_data != new_data:
            changes.append((harness, path, new_data))

    source = Path(__file__).with_name("agent-activity.py")
    code = source.read_text(encoding="utf-8")
    helper_updated = not HELPER.exists() or HELPER.read_text(encoding="utf-8") != code
    if helper_updated:
        replace_file(HELPER, code, 0o700)
    if "hana" in harnesses:
        install_hana_observer(helper_updated)
    if not changes:
        print("All selected hooks already installed")
        return

    backup_root = SUPPORT / "config-backups"
    backup_root.mkdir(mode=0o700, exist_ok=True)
    timestamp = datetime.now().strftime("%Y%m%d-%H%M%S-")
    backup = Path(tempfile.mkdtemp(dir=backup_root, prefix=timestamp))
    for harness, path, data in changes:
        mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
        if path.exists():
            shutil.copy2(path, backup / f"{harness}.json")
        replace_file(path, json.dumps(data, ensure_ascii=False, indent=2) + "\n", mode)
        print(f"Installed {harness} hooks in {path}")
    print(f"Config backups: {backup}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("harness", nargs="+", choices=[*CONFIGS, "hana"])
    install(parser.parse_args().harness)
