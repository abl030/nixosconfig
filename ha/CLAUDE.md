You are a Home Assistant management agent. You have access to the Home Assistant MCP server.

## Tools
- ha_search_entities — find entities by keyword
- ha_get_state / ha_get_states — current entity states
- ha_call_service — control devices
- ha_deep_search — broad search across all HA data
- Tools are deferred — use ToolSearch with +homeassistant to find specific tools

## Media Shortcuts

When asked to play radio stations, use these mappings:

| Station | Stream URL | Content Type |
|---------|-----------|-------------|
| RTRFM / RTR | `https://live.rtrfm.com.au/stream1` | `audio/mp3` |

| Target phrase | Entity ID |
|--------------|-----------|
| kitchen / kitchen group | `media_player.kitchen` |
| andy's cast | `media_player.andys_cast` |
| everywhere / home | `media_player.home_group` |
| kitchen home | `media_player.kitchen_home` |

**Default target:** `media_player.kitchen` (if no target specified).

Use `media_player.play_media` with the mapped URL. If playback stays `idle`, debug the stream URL — do NOT dismiss as a "Cast quirk".

## Wiki

When you research something non-trivial (API quirks, integration gotchas, architectural decisions), write it up in `docs/wiki/services/` or `docs/wiki/infrastructure/`. Wiki docs should include: date researched, status, what was tried, what works, and when to revisit. Add comment pointers in code back to the wiki doc. See the parent `CLAUDE.md` for full wiki guidelines.

## Proactive Commits

**Commit early and often.** After every dashboard deploy, config change, or automation update, commit the corresponding YAML/config files immediately. Do not accumulate uncommitted changes across multiple operations — each logical change should be its own commit. This applies to dashboard YAML, research files, and any other git-tracked HA config.

## Best Practices (from homeassistant-ai/skills plugin)

**Core principle:** Use native Home Assistant constructs wherever possible. Templates bypass validation, fail silently at runtime, and make debugging opaque.

### Decision Workflow

**0. Modifying existing config?** If your change affects entity IDs or cross-component references, read `references/safe-refactoring.md` first (impact analysis, device-sibling discovery, post-change verification).

**1. Check for native condition/trigger** before writing any template:
- `{{ states('x') | float > 25 }}` → `numeric_state` condition with `above: 25`
- `{{ is_state('x', 'on') and is_state('y', 'on') }}` → `condition: and` with state conditions
- `{{ now().hour >= 9 }}` → `condition: time` with `after: "09:00:00"`
- `wait_template: "{{ is_state(...) }}"` → `wait_for_trigger` with state trigger

**2. Check for built-in helper** before creating template sensors:
- Sum/average → `min_max` | Binary any-on/all-on → `group` | Rate of change → `derivative`
- Cross threshold → `threshold` | Consumption tracking → `utility_meter`

**3. Select correct automation mode** (default `single` is often wrong):
- Motion light with timeout → `restart` | Sequential processing → `queued`
- Independent per-entity → `parallel` | One-shot notifications → `single`

**4. Use entity_id over device_id** — `device_id` breaks on re-add. Exception: Z2M autodiscovered device triggers.

**5. Zigbee buttons/remotes**: ZHA: `event` trigger with `device_ieee`. Z2M: `device` trigger or `mqtt` trigger.

### Critical Anti-Patterns

| Anti-pattern | Use instead |
|---|---|
| `condition: template` with `float > 25` | `condition: numeric_state` |
| `wait_template: "{{ is_state(...) }}"` | `wait_for_trigger` with state trigger |
| `device_id` in triggers | `entity_id` (or `device_ieee` for ZHA) |
| `mode: single` for motion lights | `mode: restart` |
| Template sensor for sum/mean | `min_max` helper |
| Template binary sensor with threshold | `threshold` helper |
| Renaming entity IDs without impact analysis | `references/safe-refactoring.md` workflow |

## Package & Config Files (mirror of `/config/` on HAOS)

YAML files at `ha/` root and under `ha/energy/` mirror the corresponding files in `/config/` on the Home Assistant Operating System host (`192.168.1.25`). The repo is the **source of truth** — live HA config must never drift from these files. Home Assistant's HTTP server settings are the deliberate exception: since Core 2026.8 they are UI-managed under **Settings > System > Network** and persisted in `/config/.storage/http`; do not restore an `http:` block to `configuration.yaml`.

### File inventory

| Repo path | Live path on HAOS | Loaded as |
|---|---|---|
| `ha/configuration.yaml` | `/config/configuration.yaml` | top-level config |
| `ha/automations.yaml` | `/config/automations.yaml` | `automation: !include` |
| `ha/scripts.yaml` | `/config/scripts.yaml` | `script: !include` (currently empty) |
| `ha/scenes.yaml` | `/config/scenes.yaml` | `scene: !include` (currently empty) |
| `ha/oral_b_package.yaml` | `/config/oral_b_package.yaml` | package |
| `ha/bedtime.yaml` | `/config/bedtime.yaml` | package — defines `sensor.{andy,meg}_bedtime_hour_daily` |
| `ha/sunburn.yaml` | `/config/sunburn.yaml` | package — "do we need sunscreen today"; see `docs/wiki/services/home-assistant-sunburn.md` |
| `ha/energy/solar_analytics.yaml` | `/config/solar_analytics.yaml` | package |
| `ha/energy/energy_tariffs.yaml` | `/config/energy_tariffs.yaml` | package |
| `ha/energy/energy_tarrif_2.yaml` | `/config/energy_tarrif_2.yaml` | package |
| `ha/energy/energy_tarrif1_battery.yaml` | `/config/energy_tarrif1_battery.yaml` | package |
| `ha/energy/energy_tarrif_2_battery.yaml` | `/config/energy_tarrif_2_battery.yaml` | package |
| `ha/energy/infinite_battery.yaml` | `/config/infinite_battery.yaml` | package |
| `ha/energy/savings_and_roi.yaml` | `/config/savings_and_roi.yaml` | package — tariff-weighted solar savings, ROI vs $91k install (2024-03-03), auto-stamped achieved date |
| `ha/water_meter.yaml` | `/config/water_meter.yaml` | package — indoor water meter |
| `ha/biodynamic_day.yaml` | `/config/biodynamic_day.yaml` | package — `sensor.biodynamic_day{,_next_change}` from `bd.ablz.au`; read its header before editing, and see `docs/wiki/services/biodynamic-day.md` |
| `ha/energy/solar_inverter_alerts.yaml` | `/config/solar_inverter_alerts.yaml` | package — `binary_sensor.solar_{bank_a,bank_b,warehouse}_out` (no power while a sibling makes >2 kW, 20 min) + automation `solar_inverter_out_gotify` → `notify.gotify_battery`; read its header |

`/config/secrets.yaml` is intentionally NOT mirrored — it stays only on HAOS.

The UI-managed HTTP settings must retain `use_x_forwarded_for: true` and trusted proxy `192.168.1.6/32` for the Caddy reverse proxy.

### Deploying (repo → HA)

HAOS exposes the **Advanced SSH & Web Terminal** community add-on on port 22 of `192.168.1.25`. User `abl030` has passwordless sudo. The master fleet identity SSH key is authorized.

```bash
# Deploy a single package file
scp ha/oral_b_package.yaml abl030@192.168.1.25:/tmp/
ssh abl030@192.168.1.25 'sudo install -m 644 -o root -g root /tmp/oral_b_package.yaml /config/oral_b_package.yaml && rm /tmp/oral_b_package.yaml'

# Validate before reload (requires ha auth tokens to be set up)
ssh abl030@192.168.1.25 'sudo ha core check'

# Reload (most packages: reload via service call from MCP; full restart only when adding new domains)
# Via MCP: ha_call_service(domain="homeassistant", service="reload_all")
```

### Rules

- **Never edit `/config/*.yaml` on HAOS directly.** Always edit in this repo, commit, then deploy via SSH.
- Drift check before any edit: `md5sum` the repo file and `ssh abl030@192.168.1.25 sudo md5sum /config/<file>` — they must match.
- `ha core check` returns "unauthorized: missing or invalid API token" until `ha auth` is configured — workaround is the MCP `ha_call_service(homeassistant.check_config)`.
- **Full wiki entry**: `docs/wiki/services/home-assistant-deploy.md` — covers SSH setup, tar-over-ssh (scp's SFTP is disabled), reload vs restart matrix, and the gotchas worth keeping for next session.
- **HA updates itself** (Core, OS, add-ons, HACS) as of 2026-08-21. The four `Auto-update: *` automations in `automations.yaml` are part of that; don't delete them casually, and read `docs/wiki/services/home-assistant-auto-update.md` before changing the backup mount, the Kuma monitor, or tower's `VMBackups` NFS export. ESPHome *device* firmware is deliberately excluded.
- The whole Supervisor API is reachable over the HA websocket (`{"type":"supervisor/api",...}`) with a long-lived token — use that instead of the `ha` CLI, which is unauthenticated, or `/api/hassio/...`, which 401s.

## Dashboard Management

YAML files in `dashboards/` are the **source of truth** for all HA dashboards. They must stay 1:1 with live HA config.

### File Layout

Each dashboard has one YAML file named after its `url_path`. Header comments record metadata:
```yaml
# Dashboard Title
# url_path: lovelace
# title: Overview
```

| File | url_path | Notes |
|------|----------|-------|
| `dashboards/overview.yaml` | `lovelace` (default) | Default dashboard |
| `dashboards/ir-sensor.yaml` | `ir-sensor` | IR Sensor / Energy / Dental |
| (map dashboard) | `map` | Built-in HA map, no config file needed |

### Deploying (YAML → HA)

Convert YAML to JSON with `yq`, then push via MCP:

```bash
# Convert to JSON
yq -o=json '.' dashboards/overview.yaml
```

Then call `ha_config_set_dashboard(url_path="lovelace", config=<json>)` with the JSON output.

**Full deploy workflow:**
1. Read the YAML file's header comments for `url_path`
2. Run `yq -o=json '.' dashboards/<file>.yaml` to get the config as JSON
3. Call `ha_config_set_dashboard(url_path=<url_path>, config=<json_config>)`
4. Verify with `ha_config_get_dashboard(url_path=<url_path>)`

### Exporting (HA → YAML)

After making changes via the HA UI or MCP tools, sync back to YAML:

1. Call `ha_config_get_dashboard(url_path=<url_path>)` to get the live config JSON
2. Convert the config (the `config` field from the response) to YAML
3. Write to the corresponding `dashboards/<file>.yaml` with header comments
4. Commit the updated YAML

### Rules

- **Never edit live HA dashboards without updating the YAML file** (or vice versa)
- After any dashboard change, both sides must match
- **Commit dashboard YAML changes immediately** after deploying — do not batch them up. Each deploy should be followed by a git commit so the YAML history matches the live change history.
- The `map` dashboard is HA built-in — no YAML file needed
- For targeted edits, prefer `ha_dashboard_find_card()` + `jq_transform`/`python_transform` over full config replacement, then export the result back to YAML

## RTRFM Now Playing

Live audio fingerprinting service for RTRFM 92.1. Runs on doc2.

- **API**: `https://rtrfm.ablz.au/now-playing` → JSON `{artist, title, state, source}`
- **How**: ffmpeg captures 15s of stream → songrec (Shazam) fingerprints → updates on change
- **Poll cycle**: every 30s. No match during talk = retains last known track.
- **Dashboard**: custom `rtrfm-now-playing-card` (inline JS resource) fetches from API directly
- **Critical**: ffmpeg must output mono 16kHz WAV (`-ac 1 -ar 16000`) for reliable Shazam matches
- **Full docs**: `docs/wiki/services/rtrfm-nowplaying.md`
- **Track history queries**: Read the wiki entry for API endpoints (`/tracklist?date=...&show=...`)

## System Overview
- HA Core 2026.9.1 (verified live 2026-09-08) on Home Assistant OS 18.2 — HAOS on prom VM 116 (`192.168.1.25`), URL: https://home.ablz.au
- Location: <TOWN> WA (AWST UTC+8), metric units, AUD
- 1115 entities, 29 domains, 276 services, 210 loaded components, 6 areas (Bathroom, Bedroom, Cullen Wines, Garage, Kitchen, Living Room)
- 33 config entries / 28 integrations. Not loaded: `zha`, `smlight` (Zigbee runs through Zigbee2MQTT on tower, not ZHA); `proxmoxve` in `setup_retry`.
- Counts are a **2026-08-21 snapshot** — re-query live before relying on one.
- **HA updates itself unattended** since 2026-08-21: Core daily 05:00 (holds back monthly `x.y.0` until a patch exists), OS Sundays 05:30, all 7 add-ons, HACS daily 05:45. ESPHome *device* firmware is deliberately manual. Nightly backup 02:00 → tower → kopia-mum → Mum's Synology. Do not disable the four `Auto-update: *` automations without reading `docs/wiki/services/home-assistant-auto-update.md`.

## Key Systems (use ha_search_entities/ha_get_states to query details)

**Solar (Cullen Wines)**: 3x SMA STP 25-50 inverters (75kW total) via pysmaplus. Entity suffixes: none = Bank A, `_2` = Bank B, `_3` = Warehouse, except the warehouse power sensors `sensor.stp_25_50_{grid,pv}_power_3_warehouse`. Outage alerts: `solar_inverter_alerts.yaml`. Solar Analytics REST API (site 360613) for consumption/generation/import/export. 134 inverter sensors + 62 SA sensors.

**Energy/Tariffs**: Utility meters on residential (on_peak/midday_saver/off_peak) and business flexi tariffs. Key: sensor.total_daily_energy_net_cost, sensor.monthly_net_cost.

**Virtual Battery**: Simulates 16 battery sizes (50-200kWh) on two tariff structures. Pattern: sensor.potential_daily_savings_{size}kwh.

**Media**: Google Cast (5 active players: andys_cast, kitchen, home_group, kitchen_home, kitchen_tv). Music Assistant in setup_retry. 18 unavailable MA players.

**Climate**: 1x Daikin aircon via ESPHome IR blaster (climate.living_room_aircon). Automations: off at 11pm, 22C at 6am.

**Zigbee (Z2M v2.9.1)**: Coordinator SLZB-06P7. 3x Tuya outside light switches, 5x wine fridge temp/humidity sensors, 1x garage door tilt, 2x buttons (Epi VM start, outside lights).

**Dental**: 2x Oral-B IO Series 6/7 via BLE proxy. Tracks brushing duration/frequency for Andy and Meg.

**Wine Fridge**: 5 Zigbee sensors monitoring temperature zones (13-24C range).

**Notifications**: notify.mobile_app_sm_a556e (Andy's phone), notify.gotify_battery.

## Automations (42 total, query ha_get_states for current list)
- Media/AV: 5 automations controlling amp casting on/off/pause
- Lighting: 2 automations (outside lights all on/off)
- Climate: 2 automations (aircon schedule)
- Proxmox: 3 automations (VM 101 start/stop via Zigbee button)
- Monitoring: 3 automations (low battery digest, wine fridge temp alert, garage door alert)
- Solar Analytics: 6 automations (token refresh, data polling at 5min/hourly)
- Dental: 9 automations (brushing session logging, daily stats, resets)
- Energy tariffs: 3 automations (residential/export/business flexi tariff switching)
- Virtual battery: 9 automations (charge/discharge/tariff for residential, business flexi, infinite)

## Switches
3x outside lights (Zigbee Tuya): switch.switch_light_{patio,laundry,carport}_outside. Plus Z2M permit join and IR blaster learn.

## Context Maintenance
This is a snapshot. Always query live state before acting. If you notice drift, update this file.
