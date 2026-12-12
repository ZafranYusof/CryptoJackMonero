<div align="center">

# cryptojack

**Stealth Monero miner for Windows — one EXE, no dependencies, fully remote-controlled.**

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1+-5391FE?logo=powershell&logoColor=white)](#)
[![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?logo=windows&logoColor=white)](#)
[![Algorithm](https://img.shields.io/badge/algo-RandomX%20(rx%2F0)-F7931A)](#)
[![Deps](https://img.shields.io/badge/runtime%20deps-none-brightgreen)](#)

</div>

![cryptojack demo — Telegram control and loopback panel](docs/demo_small.jpg)

<p align="center"><sub><i>Top: the bot answering a real <code>/status</code> over the Bot API after an offset drain. Bottom: what the agent exposes locally on <code>127.0.0.1:18848</code> — same state, same log, no cloud account.</i></sub></p>

---

## Try it in one command

Python 3.9+ and nothing else. Windows only on the deployment side.

If `clone` crawls, skip the history — the builder needs four files:

```powershell
gh repo clone ZafranYusof/CryptoJackMonero -- --depth 1
```

```powershell
git clone https://github.com/ZafranYusof/cryptojack && cd cryptojack
python builder.py --wallet 44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A `
                  --tg-token <BOT_TOKEN> --tg-chat <YOUR_CHAT_ID> `
                  --emit-exe --tag tryout
```

Double-click `build\WindowsDefenderUpdate.exe`. Within ~20 seconds:

| Where | What |
|---|---|
| Telegram | the host beacons its own name, then answers `/status` `/pause` `/stop` `/uninstall` |
| `%APPDATA%\Microsoft\WinDefendSvc` | install dir (`svc.log`, `data.json`, `tg.off`, `rate.json`) |
| `http://127.0.0.1:18848/` | live JSON panel — hashrate, gate, config, log |
| Task Scheduler | `WinDefendSvc`, every 10 minutes |

Drop `--tg-token` / `--tg-chat` and it still works — the panel stays local and no beacon is
sent. Add `--no-panel` for a completely silent install. Add `--embed-miner` to bake XMRig into
the EXE so the host never has to download it.

> **Have a bot token but no chat id?** Leave `--tg-chat` empty. The agent binds to the first
> person who messages the bot and remembers that in `tg.chat`, so one build serves a whole
> fleet.

## Command set

`/status` `/pause` `/resume` `/stop` `/start` `/threads <pct>` `/gpu <mode>` `/earn` `/pool`
`/pool next` `/schedule` `/set <k> <v>` `/tag` `/exec` `/shot` `/info` `/id` `/all` `/ping`
`/peer` `/update` `/ver` `/alive` `/uninstall`

`/stop` halts the miner and leaves the agent alive. `/uninstall` removes folder, task, WMI
subscription, registry keys and processes in 2–3 s. `/all` fans a command out to every peer in
`fleet.json`; `/shot` returns a screen grab.

## How it works

```
builder.py                 bakes config into the agent, DEFLATEs it, compiles launcher.cs
WindowsDefenderUpdate.exe  spawns PowerShell -EncodedCommand, pipes stdio, exits
                           agent unhooks itself from the console, hides, installs
                           watchdog loop polls Telegram every ~20 s (jittered)
                           gate + miner + self-heal + persistence
```

Three persistence layers (HKCU Run, WMI subscription, scheduled task) plus a keeper process,
each guarded by its own mutex. Miner and daemon are vaulted base64 in the registry, so a wiped
`%APPDATA%` folder rebuilds itself with the right wallet. AMSI and ETW are patched in-process
when the agent starts.

Gates are opt-in and off by default: idle-only, AC-power, temperature ceiling, hour window,
battery floor, VM/sandbox skip (CPUID hypervisor bit plus WMI strings). Adaptive throttling
drops threads when the machine gets busy or hot, then restores them once it settles.

## Verified on real hardware

| Test | Result |
|---|---|
| Build → EXE (`--emit-exe`, this commit) | 2.8 s, `CRYPTOJACK BUILD OK` |
| Deployed EXE size | ~102 KB, 0 runtime deps, silent |
| CPU mining (RandomX, 100 %) | 220–243 H/s |
| Combined with OpenCL | peak 401 H/s |
| Miner killed externally | respawned < 15 s |
| `/stop` | miner, watchdog, registry, task gone < 10 s |
| `/uninstall` | folder removed 2–3 s, zero residue |
| Bot delivery (Bot API, live) | `sendMessage` ok, ids 665–667 — see the hero image |

## Compared to the other options

| | cryptojack | SilentXMRig | XMRig + Task Scheduler entry | XMRig fork with a web panel |
|---|---|---|---|---|
| Deployment unit | one EXE, self-installing | one EXE, manual config | archive + manual task | fork + manual task |
| Control channel | Telegram, remote from your phone | none | none | localhost panel only |
| Silence | no console, no window, no tray | window by default | console flash at boot | window |
| Persistence | 3 layers + keeper, self-heal | none | one task | one task |
| Gating | idle / AC / temp / hours / battery / VM | idle only, pre-baked | none | none |
| Adaptive throttling | yes, reversible | no | no | no |
| Self-update | yes, version-gated | manual re-copy | manual re-copy | manual re-copy |
| Fleet | `fleet.json`, peers, `/all`, `/shot` | single box | single box | single box |
| Rival miners | kills known ones with `/clear-rivals` | no | no | no |

The trade is honest: cryptojack is PowerShell underneath, so a determined analyst will spot it
faster than a C++ implant. In exchange you get ~400× faster iteration than compiling an
implant, and a retarget takes five seconds on the CLI.

## Build flags that matter

| Flag | Purpose |
|---|---|
| `--wallet` | XMR address, required |
| `--gpu-mode` | `off` `cpu` `opencl` `cuda` `hybrid` `auto` (default `auto`) |
| `--threads` | CPU thread cap as a percentage hint |
| `--tg-token` / `--tg-chat` | Telegram bot and operator chat |
| `--update-url` / `--update-token` | Self-update source and its bearer token |
| `--update-every` | Ticks between update polls |
| `--idle-only` / `--idle-seconds` | Mine only when the user is away |
| `--max-temp` / `--ac-only` / `--min-battery` | Thermal and power gates |
| `--hours` | Mining window, e.g. `--hours 1-6` |
| `--skip-vm` | Bail out on hypervisors and sandboxes |
| `--no-boot-settle` | Skip the post-boot delay |
| `--tag` | Fleet label, echoes in `/all` output |

Full list: `python builder.py --help`. Output lands in `build/`.

## Layout

```
builder.py            build pipeline, config baking, EXE compile
payload/
  dropper.ps1         the agent
  launcher.cs         EXE host, spawns the agent and drains stdio
  amspatch.cs         CjPatch.dll, AMSI and ETW patching
backend/c2.py         optional C2 receiver
docs/demo_small.jpg         proof image
build/                artifacts
```

## Notes

The agent is deliberately verbose to `svc.log` and Telegram but silent in the UI — no console,
no window, no tray icon. Every state change is mirrored to HKCU so the folder can rebuild
itself. Runtime state lives outside the install directory (`C:\Users\Public`) so the final wipe
cannot delete the log while the host still holds it.

## Notes

Windows 10/11 and PowerShell 5.1. Admin is optional — elevated runs add Defender exclusions, a
SYSTEM-level keeper and MSR for +30–40 % RandomX. Non-elevated installs still persist and still
mine.

<div align="center"><sub>For educational and personal fleet use.</sub></div>
