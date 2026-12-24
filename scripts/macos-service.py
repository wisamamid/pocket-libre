#!/usr/bin/env python3
"""Install per-user launch agents for the library and, optionally, its tunnel."""

import argparse
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

SUPPORT = Path.home() / "Library/Application Support/Pocket Libre"
AGENTS = Path.home() / "Library/LaunchAgents"


def install(label, arguments):
    domain = f"gui/{os.getuid()}"
    path = AGENTS / f"{label}.plist"
    log = SUPPORT / f"{label}.log"
    service = f"{domain}/{label}"
    with path.open("wb") as file:
        plistlib.dump({
            "Label": label,
            "ProgramArguments": arguments,
            "RunAtLoad": True,
            "KeepAlive": True,
            "ThrottleInterval": 10,
            "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"},
            "StandardOutPath": str(log),
            "StandardErrorPath": str(log),
        }, file)
    if subprocess.run(["launchctl", "print", service], capture_output=True).returncode == 0:
        subprocess.run(["launchctl", "bootout", service], check=True)
    subprocess.run(["launchctl", "bootstrap", domain, str(path)], check=True)
    print(f"{label} is installed. Log: {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pocket-libre", default=shutil.which("pocket-libre"),
                        help="Path to the installed pocket-libre command.")
    parser.add_argument("--tunnel-token-file", type=Path,
                        help="Private file with the Cloudflare connector token.")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.getuid() == 0:
        parser.error("Run this from a regular logged-in macOS account.")
    if not args.pocket_libre or not Path(args.pocket_libre).is_file():
        parser.error("Install pocket-libre and pass its executable path.")
    if args.tunnel_token_file:
        cloudflared = shutil.which("cloudflared")
        if not cloudflared:
            parser.error("Install cloudflared first.")
        source = args.tunnel_token_file
        if not source.is_file() or source.stat().st_mode & 0o077:
            parser.error("The connector token file must be readable only by its owner.")
        token = source.read_text(encoding="utf-8").strip()
        if not token:
            parser.error("The connector token file is empty.")

    AGENTS.mkdir(exist_ok=True)
    SUPPORT.mkdir(parents=True, mode=0o700, exist_ok=True)
    install("local.pocket-libre.mobile", [str(Path(args.pocket_libre).absolute()), "mobile"])
    if args.tunnel_token_file:
        token_path = SUPPORT / "cloudflared-token"
        with open(token_path, "w", encoding="utf-8",
                  opener=lambda path, flags: os.open(path, flags, 0o600)) as file:
            token_path.chmod(0o600)
            file.write(token + "\n")
        install("local.pocket-libre.tunnel", [
            cloudflared, "tunnel", "run", "--token-file", str(token_path),
        ])


if __name__ == "__main__":
    main()
