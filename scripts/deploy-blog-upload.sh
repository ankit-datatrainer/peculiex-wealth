#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
npm --prefix backend ci --omit=dev
npm --prefix frontend ci --include=dev
npm --prefix frontend run build

sudo python3 - <<'PY'
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile


HOSTS = {"finvoq.com", "www.finvoq.com"}
MIN_SIZE = 25 * 1024**2
FILE_HEADER = re.compile(r"^# configuration file (/.+):$", re.M)
TOKEN = re.compile(
    r"""#[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[{};]|"""
    r"""(?:\\.|[$]\{[^}\s]+\}|[^\s#{};"'\\])+"""
)


def has_small_limit(value):
    match = re.fullmatch(r"([0-9]+)([kKmMgG]?)", value.strip("'\""))
    if not match:
        raise ValueError(f"Unsupported Nginx size: {value}")
    count, unit = match.groups()
    size = int(count) * {"": 1, "k": 1024, "m": 1024**2, "g": 1024**3}[unit.lower()]
    return 0 < size < MIN_SIZE


def updated_config(source):
    edits = []
    blocks = []
    words = []
    matched = False
    for token in TOKEN.finditer(source):
        word = token.group()
        if word.startswith("#"):
            continue
        if word == "{" and words:
            kind = words[0].group()
            blocks.append({
                "kind": kind, "start": token.end(), "names": set(),
                "limits": [], "server_limit": False
            })
            words = []
        elif word == ";":
            if words and blocks:
                name = words[0].group()
                block = blocks[-1]
                if name == "server_name" and block["kind"] == "server":
                    block["names"].update(item.group().strip("'\"") for item in words[1:])
                if name == "client_max_body_size" and len(words) == 2:
                    if block["kind"] == "server":
                        block["server_limit"] = True
                    if block["kind"] in {"server", "location"}:
                        block["limits"].append(words[1])
            words = []
        elif word == "}":
            block = blocks.pop()
            if block["kind"] == "location" and blocks:
                blocks[-1]["limits"].extend(block["limits"])
            if block["kind"] == "server" and block["names"] & HOSTS:
                matched = True
                if not block["server_limit"]:
                    # Insert on its own line even when the original server is on one line.
                    start = block["start"]
                    edits.append((start, start, "\n    client_max_body_size 25m;\n"))
                for limit in block["limits"]:
                    if has_small_limit(limit.group()):
                        edits.append((limit.start(), limit.end(), "25m"))
            words = []
        else:
            words.append(token)
    for start, end, value in sorted(edits, reverse=True):
        source = source[:start] + value + source[end:]
    return matched, source


def replace_file(file, data):
    original = file.stat()
    with tempfile.NamedTemporaryFile(dir=file.parent, prefix=".finvoq-", delete=False) as handle:
        temp = Path(handle.name)
        try:
            handle.write(data)
            handle.close()
            os.chown(temp, original.st_uid, original.st_gid)
            os.chmod(temp, original.st_mode & 0o7777)
            os.replace(temp, file)
        finally:
            temp.unlink(missing_ok=True)


dump = subprocess.run(["nginx", "-T"], check=True, stdout=subprocess.PIPE, text=True)
files = sorted({Path(name).resolve(strict=True) for name in FILE_HEADER.findall(dump.stdout)})
changes = {}
found = False
for file in files:
    original = file.read_bytes()
    if b"finvoq.com" not in original or b"server_name" not in original:
        continue
    matched, updated = updated_config(original.decode("utf-8"))
    found |= matched
    if updated.encode("utf-8") != original:
        changes[file] = (original, updated.encode("utf-8"))
if not found:
    raise SystemExit("Nginx did not report an active server block named finvoq.com or www.finvoq.com.")

if changes:
    backup_dir = Path(tempfile.mkdtemp(prefix="finvoq-nginx-", dir="/var/backups"))
    applied = []
    try:
        for i, (file, (original, updated)) in enumerate(changes.items(), start=1):
            backup = backup_dir / f"{i}-{file.name}"
            shutil.copy2(file, backup)
            print(f"Nginx backup for {file}: {backup}", flush=True)
            replace_file(file, updated)
            applied.append((file, original))
        subprocess.run(["nginx", "-t"], check=True)
        subprocess.run(["systemctl", "reload", "nginx"], check=True)
    except BaseException:
        for file, original in reversed(applied):
            replace_file(file, original)
        raise
else:
    subprocess.run(["nginx", "-t"], check=True)
    # Also covers a rerun after a config edit was saved but not loaded.
    subprocess.run(["systemctl", "reload", "nginx"], check=True)
PY

pm2 restart finvoq-backend --update-env
pm2 restart finvoq-frontend --update-env
pm2 save
pm2 status
