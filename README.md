<div align="center">

# cryptojack

**Stealth Monero miner for Windows — one EXE, no dependencies, fully remote-controlled.**

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1+-5391FE?logo=powershell&logoColor=white)](#)
[![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?logo=windows&logoColor=white)](#)
[![Algorithm](https://img.shields.io/badge/algo-RandomX%20(rx%2F0)-F7931A)](#)
[![Deps](https://img.shields.io/badge/runtime%20deps-none-brightgreen)](#)

</div>

---

## What it is

A build pipeline that compiles a PowerShell agent plus an XMRig binary into a **single
signed-looking EXE**. The agent installs itself, hides in `%APPDATA%`, mines only when the
machine is idle, survives reboots through three independent persistence layers, and takes
orders over Telegram.

Built for a fleet, not a single box: each host registers itself, reports heartbeats, and a
loopback panel exposes live state. The daemon can update itself from a remote payload, so a
fix lands on every victim without touching the machines again.

## Feature set

| Area | What it does |
|---|---|
| **Deployment** | Single EXE, DEFLATE payload, no runtime deps, silent by default |
| **Stealth** | `RuntimeHost.exe` + `WinDefendSvc` naming, hidden and system attributes, AMSI and ETW patching |
| **Gating** | Idle-only, AC-power, temperature ceiling, hour window, battery floor, VM and sandbox skip |
| **Persistence** | HKCU Run, WMI subscription, scheduled task; keeper and watchdog with mutex discipline |
| **Self-heal** | Miner and daemon vaulted in the registry as base64; signature and hash gates restore a tampered copy |
| **Fleet** | Machine ID, `fleet.json`, peer registry, remote spawn over SMB/WMI |
| **Control** | Telegram command set, HMAC-signed C2, loopback JSON panel |
| **Maintenance** | Self-update with version gate, config repair, log rotation, pooled failover |

## Requirements

Windows 10 or 11, PowerShell 5.1. Nothing to install. Admin is optional — elevated runs add
Defender exclusions, a SYSTEM-level keeper and MSR. Non-elevated installs still persist and
still mine.

## Build

```bash
python builder.py --wallet <XMR_ADDRESS> --tg-token <BOT_TOKEN> --tg-chat <CHAT_ID> \
                  --emit-exe --embed-miner --tag prod
```

| Flag | Purpose |
|---|---|
| `--wallet` | XMR address, required |
| `--gpu-mode` | `off` `cpu` `opencl` `cuda` `hybrid` `auto` (default `auto`) |
| `--threads` | CPU thread cap |
| `--tg-token` / `--tg-chat` | Telegram bot and operator chat |
| `--update-url` / `--update-token` | Self-update source and its bearer token |
| `--update-every` | Ticks between update polls |
| `--hours` / `--battery-min` | Mining window and battery floor |
| `--no-boot-settle` | Skip the post-boot delay |
| `--tag` | Fleet label |

Output lands in `build/`.

## Telegram control

`/status` `/pause` `/resume` `/stop` `/start` `/threads` `/gpu` `/earn` `/pool`
`/pool next` `/schedule` `/set` `/tag` `/exec` `/shot` `/info` `/id` `/all` `/ping`
`/peer` `/update` `/ver` `/alive` `/uninstall`

`/stop` halts without killing the agent. `/uninstall` removes every trace — folder, task,
WMI subscription, registry keys, running processes.

## Layout

```
builder.py            build pipeline, config baking, EXE compile
payload/
  dropper.ps1         the agent
  launcher.cs         EXE host, spawns the agent and drains stdio
backend/c2.py         optional C2 receiver
build/                artifacts
```

## Verified

| Test | Result |
|---|---|
| CPU mining (RandomX) | 220-243 H/s |
| Combined with OpenCL | peak 401 H/s |
| Deployed EXE size | ~342 KB, silent, 0 deps |
| Miner killed externally | respawned in 15 s |
| `/stop` | miner, watchdog, registry, task gone in 10 s |
| `/uninstall` | folder removed in 2-3 s, zero residue |

## Notes

The agent is deliberately verbose to `svc.log` and to Telegram, but silent in the UI — no
console, no window, no tray icon. Every state change is mirrored to HKCU, so a wiped
`%APPDATA%` folder can rebuild itself with the right wallet and pool.

Runtime state lives outside the install directory (`C:\Users\Public`) so the wipe cannot
delete the log while the final PowerShell host still holds it.

<div align="center"><sub>For educational and personal fleet use.</sub></div>
