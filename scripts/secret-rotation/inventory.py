#!/usr/bin/env python3
"""Every sops secret key must be accounted for in inventory.json.

Each "<file>:<KEY>" entry is one of:
  {"recipe": "<name>"}   rotate with `scripts/rotate-secret <name>`
  {"exempt": "<why>"}    deliberately never rotated (encrypts or identifies data)
  {"rotated": "<when, commit>"}  rotated by hand after the post-quantum
                         re-encryption; current, but no recipe yet
  {"config": "<why>"}    not a secret (identifier, path, URL, setting) kept
                         in a sops file next to secrets; never rotated
  {"dead":   "<why>"}    unused copy or leftover; delete it
  {"todo":   "<note>"}   live secret, not rotated since it sat under X25519
                         recipients in public git history; needs rotating

--check   fail on keys missing from the inventory, entries whose key is gone,
          and recipes without a script (checks.secretRotationInventory)
--update  add missing keys as todo and drop entries whose key is gone
--report  counts per state
--list [STATE]  keys per state (all states if omitted), grouped by state

Reads key names only: sops leaves them in plaintext, values stay encrypted.
docs/wiki/infrastructure/secret-rotation.md
"""
import json
import re
import sys
from pathlib import Path

ROOT = (Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[1] != "--list"
        else Path(__file__).resolve().parents[2])
SECRETS = ROOT / "secrets"
INV = ROOT / "scripts/secret-rotation/inventory.json"
RECIPES = ROOT / "scripts/secret-rotation"
SKIP = {".sops.yaml", "readme.md"}


def keys_of(path: Path):
    rel = path.relative_to(ROOT).as_posix()
    text = path.read_text(errors="replace")
    name = path.name
    if name.endswith(".env"):
        ks = [m.group(1) for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)=ENC\[", text, re.M)
              if not m.group(1).startswith("sops_")]
    elif name.endswith((".yaml", ".yml")):
        ks = [m.group(1) for m in re.finditer(r"^([^\s#:][^:]*):", text, re.M) if m.group(1) != "sops"]
    else:
        try:
            doc = json.loads(text)
            ks = [k for k in doc if k != "sops"]
        except ValueError:
            ks = []
    if not ks:  # binary/whole-file secret: sops stores it under "data"
        ks = ["data"]
    return [f"{rel}:{k}" for k in ks]


def current():
    out = []
    for p in sorted(SECRETS.rglob("*")):
        if p.is_file() and p.name not in SKIP and not p.name.startswith("."):
            out.extend(keys_of(p))
    return out


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--check"
    inv = json.loads(INV.read_text()) if INV.exists() else {}
    have = current()
    missing = [k for k in have if k not in inv]
    stale = [k for k in inv if k not in have]
    bad = [k for k, v in inv.items()
           if "recipe" in v and not (RECIPES / f"{v['recipe']}.sh").is_file()]
    if mode == "--update":
        for k in missing:
            inv[k] = {"todo": "no recipe yet"}
        for k in stale:
            del inv[k]
        INV.write_text(json.dumps(dict(sorted(inv.items())), indent=2) + "\n")
        print(f"added {len(missing)}, removed {len(stale)}")
        return 0
    if mode == "--list":
        want = sys.argv[2] if len(sys.argv) > 2 else None
        by = {}
        for k, v in inv.items():
            st = next(iter(v))
            if want in (None, st):
                by.setdefault(st, []).append(k)
        for st in sorted(by):
            print(f"## {st} ({len(by[st])})")
            for k in sorted(by[st]):
                print(f"  {k}")
        return 0
    if mode == "--report":
        counts = {}
        for v in inv.values():
            s = next(iter(v))
            counts[s] = counts.get(s, 0) + 1
        print(json.dumps(counts))
        return 0
    errs = [f"not in inventory: {k}" for k in missing]
    errs += [f"key no longer exists: {k}" for k in stale]
    errs += [f"recipe script missing: {k} -> {inv[k]['recipe']}.sh" for k in bad]
    if errs:
        print("scripts/secret-rotation/inventory.json is out of date "
              "(run scripts/secret-rotation/inventory.py --update, then classify):", file=sys.stderr)
        print("\n".join(errs), file=sys.stderr)
        return 1
    print(f"{len(inv)} secret keys accounted for")
    return 0


if __name__ == "__main__":
    sys.exit(main())
