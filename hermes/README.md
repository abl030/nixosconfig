# Hermes configuration tracked from nixosconfig

This directory holds the git-tracked Hermes pieces for the doc1/default profile integration.

## What is tracked

- `config/default/config.yaml` — the default-profile Hermes config used on doc1. It contains no API tokens; secrets remain in `~/.hermes/.env`, `~/.hermes/auth.json`, and `/run/secrets/...`.
- `skills/homelab-agents/*/SKILL.md` — Hermes skills migrated from `.claude/agents/*.md` so the Claude-style homelab subagents are visible to Hermes and tracked in git.

## Live checkout

On doc1 Hermes reads this directory from its own clone, not the operator checkout:
`~/.hermes/config.yaml` is symlinked to

```text
/home/abl030/.hermes/nixosconfig-live/hermes/config/default/config.yaml
```

and `skills.external_dirs` points at `~/.hermes/nixosconfig-live/hermes/skills`.
Edits Hermes makes there (`hermes config ...`, skill self-improvement) reach this
repo as a `hermes/self-edits-*` PR opened hourly by `hermes-self-edit-sync`
(`hosts/proxmox-vm/hermes-self-edits.nix`). Edit these files in a normal
worktree and land them on master; the sync carries them into the clone.

## MCP layout

The config declares MCP servers using the existing repo wrappers:

- `nixos` → `uvx mcp-nixos` (small/default CLI toolset `mcp-nixos`)
- `homeassistant` → `scripts/mcp-homeassistant.sh` (`mcp-homeassistant`, opt-in)
- `playwright` → `scripts/mcp-playwright.sh` (`mcp-playwright`, opt-in)

pfSense and UniFi have no MCP server (#244): their skills drive `scripts/pfsense-api`
and `scripts/unifi-api` through the terminal tool. Those two skills are symlinks to
`.claude/agents/{pfsense,unifi}.md`, so there is one copy to maintain.
- `mailsearch` → `scripts/mcp-mailsearch.sh` configured but disabled; enable only for human-present doc1 sessions, never always-on/gateway/cron.

## Common usage

```sh
# TUI with live subagent tree
hermes --tui

# Direct pfSense-focused session
hermes --tui --skills homelab-agents,pfsense

# Direct UniFi-focused session
hermes --tui --skills homelab-agents,unifi --toolsets skills,terminal,file

# Direct Home Assistant-focused session
hermes --tui --skills homelab-agents,homeassistant --toolsets mcp-homeassistant,skills,terminal,file
```

In the TUI, use `/agents` to watch delegated subagents live.

## Verification

```sh
hermes skills list | grep homelab-agents
hermes mcp list
hermes mcp test nixos
hermes mcp test homeassistant
hermes mcp test playwright
```
