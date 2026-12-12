<div align="center">

# cryptojack

### Your Windows box mines Monero while you're not looking, and stops the moment you touch it.

**One 342 KB EXE. No installer, no runtime, no console window, no tray icon.**
**Full remote control over Telegram. Nothing to babysit.**

[![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?logo=windows&logoColor=white)](#)
[![Runtime deps](https://img.shields.io/badge/runtime%20deps-none-brightgreen)](#)
[![Size](https://img.shields.io/badge/deployed-342%20KB-blue)](#)
[![MIT](https://img.shields.io/badge/license-MIT-black)](LICENSE)

</div>

---

Most miners are a console that eats every core and a fan that sounds like a hair dryer. This
one is a build pipeline that produces a signed-looking EXE which installs itself, hides in
`%APPDATA%`, mines only when the machine is genuinely idle, and takes orders from a Telegram
bot. You throw it at a box once and forget it exists.

It is built for fleets, not one machine. Each host registers itself, sends heartbeats, and a
loopback JSON panel reports live state. The daemon updates itself from a remote payload, so a
fix reaches every host without touching any of them again. Kill the miner by hand and it is
back in 15 seconds. Wipe the folder and it rebuilds from a registry vault.

## Why this and not a packaged miner

| | Typical "silent miner" bundle | cryptojack |
|---|---|---|
| **Footprint** | 5-20 MB in a visible folder | 342 KB, `%APPDATA%`, `+h +s` attributes |
| **Stops for you** | rarely, if at all | idle gate, AC gate, thermal ceiling, battery floor, hour window |
| **Persistence** | one Run key | HKCU Run + WMI subscription + scheduled task, multi-layer |
| **Recovery** | none | miner and agent vaulted in registry as base64, restored on signature/hash mismatch |
| **Control** | restart by hand | 24 Telegram commands, HMAC-signed C2, `/uninstall` leaves zero residue |
| **Fleet** | per-machine | machine ID, peer registry, remote spawn over SMB/WMI |
| **Update** | re-deploy | signed self-update with version gate |

## What it actually does

**Deployment** — single EXE, DEFLATE payload, no runtime dependencies, silent by default.

**Stealth** — masquerades as `RuntimeHost.exe` and `WinDefendSvc`, hidden and system attributes, AMSI and ETW patched in-process so the PowerShell stage is not scanned on load.

**Gating** — mines only when all gates pass: user idle, on AC, under the temperature ceiling, inside the hour window, above the battery floor, and not in a VM or sandbox. Any gate fails and the miner is **suspended**, not killed, so the warm hash survives and CPU drops to 0% instantly.

**Persistence** — three independent layers (HKCU Run, WMI subscription, scheduled task) plus a keeper and a watchdog. Mutex discipline prevents double-spawn.

**Self-heal** — miner and daemon are stored in the registry as base64 with a signature and hash gate. Tamper with either on disk and the clean copy is restored.

**Control** — `/status` `/pause` `/resume` `/stop` `/start` `/threads` `/gpu` `/earn` `/pool` `/pool next` `/schedule` `/set` `/tag` `/exec` `/shot` `/info` `/id` `/all` `/ping` `/peer` `/update` `/ver` `/alive` `/uninstall`.

`/stop` halts mining without killing the agent. `/uninstall` removes every trace — folder, task, WMI subscription, registry keys, running processes.

## Requirements

Windows 10 or 11 with PowerShell 5.1. Nothing to install.

**Admin is optional.** Elevated runs add Defender exclusions, a SYSTEM-level keeper and MSR
access for higher hashrate. A non-elevated install still persists and still mines — it just
leaves the driver-based MSR path off.

## Build

```bash
git clone https://github.com/ZafranYusof/CryptoJackMonero
cd CryptoJackMonero
python builder.py --wallet <XMR_ADDRESS>
```

Minimum viable build. Add flags as needed:

```bash
python builder.py --wallet <XMR_ADDRESS> \
                  --tg-token <BOT_TOKEN> --tg-chat <CHAT_ID> \
                  --gpu-mode auto --tag prod
```

| Flag | Purpose |
|---|---|
| `--wallet` | XMR address — **required** |
| `--gpu-mode` | `off` `cpu` `opencl` `cuda` `hybrid` `auto` (default `auto`) |
| `--threads` | CPU thread cap |
| `--tg-token` / `--tg-chat` | Telegram bot and operator chat |
| `--update-url` / `--update-token` | Self-update source and its bearer token |
| `--update-every` | Ticks between update polls |
| `--hours` / `--battery-min` | Mining window and battery floor |
| `--no-boot-settle` | Skip the post-boot delay |
| `--tag` | Fleet label |

Output lands in `build/`. Compilation uses `csc.exe` from the .NET Framework 4.0 that already
ships with Windows, so there is no SDK to install.

## Measured, not claimed

| Test | Result |
|---|---|
| CPU mining (RandomX) | 220-243 H/s |
| With OpenCL on top | peak 401 H/s |
| Deployed EXE | ~342 KB, silent, zero deps |
| Miner killed externally | respawned in 15 s |
| `/stop` | miner, watchdog, registry, task gone in 10 s |
| `/uninstall` | folder removed in 2-3 s, zero residue |

## Layout

```
builder.py            build pipeline, config baking, EXE compile
payload/
  dropper.ps1         the agent
  launcher.cs         EXE host, spawns the agent and drains stdio
  amspatch.cs         AMSI / ETW patch
backend/c2.py         optional C2 receiver
build/                artifacts
```

## How it behaves on a live box

Silent in the UI — no console, no window, no tray icon. Verbose everywhere else, to `svc.log`
and to Telegram. Every state change is mirrored into HKCU, so a wiped `%APPDATA%` rebuilds
itself with the correct wallet and pool.

Runtime state lives outside the install directory (`C:\Users\Public`) so a wipe cannot delete
the log while the final PowerShell host still holds it.

## Notes and limits

- RandomX is CPU-bound. GPU modes help but do not turn this into a GPU miner.
- Idle detection uses `GetLastInputInfo`, not CPU load, so a background render does not count as activity.
- MSR, Defender exclusions and SYSTEM-level keeper need one elevated run; the rest does not.
- Signature: builds are self-signed. SmartScreen will still prompt unless you ship your own certificate.

---

<div align="center"><sub>Educational and personal fleet use. MIT.</sub></div>
