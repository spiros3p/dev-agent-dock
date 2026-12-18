#!/usr/bin/env python3
"""Seed or migrate the opencode config to V2. Never fails the boot.

Usage: migrate-opencode.py <path> [--seed]

  missing file + --seed: write the V2 SearXNG config
  existing file:         convert V1 `mcp.<name>` to V2 `mcp.servers.<name>`
                         (backup: <path>.v1.bak), keeping other keys
  missing file, no seed: no-op

V2 accepts JSONC, so comments and trailing commas are stripped before parsing.
Rewriting drops comments/formatting but keeps every config key.
"""
import json
import os
import shutil
import sys

SCHEMA = "https://opencode.ai/config.json"


def seed_cfg():
    return {
        "$schema": SCHEMA,
        "mcp": {"servers": {"searxng": {
            "type": "local",
            "command": ["mcp-searxng"],
            "environment": {"SEARXNG_URL": "{env:SEARXNG_URL}"},
        }}},
    }


def strip_jsonc(text):
    """Drop // and /* */ comments and trailing commas, respecting strings."""
    out, i, n = [], 0, len(text)
    in_str, esc = False, False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if esc:
                esc = False
            elif c == "\\":
                esc = True
            elif c == '"':
                in_str = False
            i += 1
            continue
        if c == '"':
            in_str = True
            out.append(c)
            i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        if c in "}]":
            j = len(out) - 1
            while j >= 0 and out[j].isspace():
                j -= 1
            if j >= 0 and out[j] == ",":
                del out[j]
        out.append(c)
        i += 1
    return "".join(out)


def write_atomic(path, cfg):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def main():
    if len(sys.argv) < 2:
        print("usage: migrate-opencode.py <path> [--seed]", file=sys.stderr)
        return 0
    path = sys.argv[1]
    do_seed = "--seed" in sys.argv[2:]
    try:
        if not os.path.exists(path):
            if do_seed:
                write_atomic(path, seed_cfg())
                print("seeded V2 config")
            return 0
        with open(path, "rb") as f:
            text = f.read().decode("utf-8-sig", errors="replace")
        try:
            cfg = json.loads(strip_jsonc(text))
        except ValueError as e:
            print("WARN: %s is not valid JSON(C): %s; left in place" % (path, e),
                  file=sys.stderr)
            print("unparseable config left in place")
            return 0
        if not isinstance(cfg, dict):
            print("WARN: %s is not a JSON object; left in place" % path,
                  file=sys.stderr)
            print("non-object config left in place")
            return 0
        mcp = cfg.get("mcp")
        if not isinstance(mcp, dict) or not mcp or "servers" in mcp:
            return 0
        shutil.copy2(path, path + ".v1.bak")
        servers = {}
        for name, value in mcp.items():
            if not isinstance(value, dict):
                continue
            if value.pop("enabled", True) is False:
                value["disabled"] = True
            servers[name] = value
        cfg["mcp"] = {"servers": servers}
        write_atomic(path, cfg)
        print("migrated V1 MCP servers (backup: %s.v1.bak)" % path)
    except Exception as e:  # never abort boot for a config problem
        print("WARN: opencode config migration failed: %s" % e, file=sys.stderr)
        print("migration failed; config left in place")
    return 0


if __name__ == "__main__":
    sys.exit(main())
