---
name: sops-decrypt
description: Decrypt and edit SOPS-encrypted secrets in this repo
---

# SOPS Secret Decryption

Secrets are sops files encrypted to post-quantum age recipients (`age1pq1…`):
each host's own key, the warm **editor** key, and the cold break-glass key.
Model and recovery: `docs/wiki/infrastructure/sops-break-glass-recovery.md`.

## Key

On doc1 the editor key is `~/.config/sops/age/keys.txt` (user `abl030`):

```bash
export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt
```

Never print secret values into the conversation, logs, commit messages or
argv. Work in a 0600 file under the job's tmp dir and shred it afterwards.

## Read one value

```bash
sops -d --extract '["KEY"]' secrets/hosts/<host>/<file>.env > "$tmp/value"
```

## Change one value (preferred)

The value goes in through a file holding a JSON string, so it never appears in
a process listing:

```bash
python3 -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read().rstrip("\n")), end="")' "$tmp/new" > "$tmp/new.json"
(cd secrets && sops set --value-file hosts/<host>/<file>.env '["KEY"]' "$tmp/new.json")
```

## Rotating a secret

Use `scripts/rotate-secret <recipe>` (`--dry-run` first). It writes every sops
copy, commits signed, pushes, deploys the consumers, restarts, verifies, and
revokes the old value last. Recipes live in `scripts/secret-rotation/`; every
sops key is classified in `scripts/secret-rotation/inventory.json`
(`checks.secretRotationInventory`). When you add a secret, run
`scripts/secret-rotation/inventory.py --update` and classify the new keys.
Guide: `docs/wiki/infrastructure/secret-rotation.md`.

## Re-encrypt / re-key

- Run `sops updatekeys --yes <file>` from inside `secrets/` so `.sops.yaml` is
  found (after recipient changes).
- Whole-file (binary) secrets: decrypt to a 0600 temp file, edit, then
  `sops -e --filename-override <path> --input-type binary --output-type binary`
  from inside `secrets/`.

## Notes

- Commit only the encrypted file; never plaintext.
- `secrets/hosts/<host>/` decrypts only on that host (plus editor and
  break-glass); `sopsRecipientScopeCheck` enforces it.
