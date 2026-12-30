<div align="center">

# WinUpdateGuard

### Disable Windows automatic updates, block automatic restarts, or both

A free PowerShell tool for Windows 10 and 11, with a simple menu and a way to undo every change.

![Windows 10 | 11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4)
![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE)
[![License: MIT](https://img.shields.io/badge/License-MIT-green)](LICENSE)

**[Download ZIP](https://github.com/grapako/WinUpdateGuard/archive/refs/heads/main.zip)** &nbsp;•&nbsp; **[Report a problem](https://github.com/grapako/WinUpdateGuard/issues)**

</div>

---

## What do you want to do?

| | Goal | Menu option |
|:---:|---|---|
| 🚫 | **Disable all automatic updates** | `3` → `3` Strict Hard Lock |
| 🔄 | **Keep updates on, but block automatic restarts** | `1` Quick Setup |
| 🔒 | **Disable updates and block restarts** | `4` → `2`, then `3` → `3` |
| 🔔 | Let Windows ask before downloading updates | `3` → `1` Notify Only |
| ⏸️ | Pause updates for as long as you want (up to 7300 days) | `3` → `2` Extended Pause |
| 🛍️ | Stop automatic Microsoft Store app updates | `5` → `1` |
| 🛡️ | Reduce automatic Windows Defender definition updates | `6` → `1` |
| 🔍 | See what is active and who restarted your PC | `2` Full Status |
| ↩️ | **Undo everything** | `9` Restore |

## How to use it

1. **[Download the ZIP](https://github.com/grapako/WinUpdateGuard/archive/refs/heads/main.zip)** and extract it to the folder where you want to keep it.
2. Double-click **`Launch-WinUpdateGuard.bat`** and accept the administrator prompt.
3. Choose an option from the menu:

```text
  [1] Quick Setup: Updates ON, Restarts BLOCKED (recommended)
  [2] View Full Status, Explained
  [3] Configure Windows Update Mode
  [4] Configure Auto-Reboot Protection
  [5] Configure Microsoft Store Auto-Updates
  [6] Configure Windows Defender Auto-Updates
  [7] Manual Update Session (with Auto-Reboot Protection)
  [8] View History of Changes
  [9] Restore the Original State of This PC
  [0] Exit
```

Before each change, the tool shows what it will do, the risks and how to undo it. Nothing else needs to be installed.

> [!IMPORTANT]
> With updates disabled, Windows does not get security patches and Microsoft Store cannot update apps. Use option `7` to update when you choose; it disables updates again when you finish.

## How it works

| Function | Method |
|---|---|
| **Disable updates** | Sets the Windows Update policy and turns off the `wuauserv`, `UsoSvc` and `WaaSMedicSvc` services |
| **Block restarts** | Turns off the Windows restart tasks, sets the restart policies and keeps the current time inside Active Hours |
| **Keep the block active** | An hourly scheduled task turns the restart tasks off again if Windows turns them on |
| **Undo** | Saves your previous settings before the first change |

<details>
<summary><b>What it adds to your PC</b></summary>

<br>

- **A scheduled task**, `WinUpdateGuard Active Hours Keeper`, only while restarts are blocked. It runs every hour as SYSTEM.
- **A file**, `WinUpdateGuard_Data.json`, in the tool's folder, with your previous settings and the history.

The tool does not send data anywhere.

</details>

<details>
<summary><b>How to uninstall it</b></summary>

<br>

Choose option `9`, check that it ends in `[OK]`, and delete the folder.

</details>

## Good to know

- **Tested on one PC**, with Windows 10 Pro 22H2. Windows 11 and Home editions are untested.
- **No tool can guarantee that Windows will never restart or update.** Option `2` shows what is really active, and tells you if Windows changed something.
- **Do not delete `WinUpdateGuard_Data.json`.** Without it, the tool can still remove the restart block, but it cannot return to the settings you had before.
- **On another PC**, download the tool again. The data file only works where it was created.
- **On work or school PCs**, your organization's policies may override these settings.
- **Your antivirus may warn you**, because the tool changes update settings and creates a SYSTEM task. You can read the code first.

Have you tried it on Windows 11 or Home? [Tell me how it went](https://github.com/grapako/WinUpdateGuard/issues). Include the text of option `2`, without your PC and user names.

## Related projects

| Project | Topic |
|---|---|
| [tsgrgo/windows-update-disabler](https://github.com/tsgrgo/windows-update-disabler) | Disabling the update services |
| [Hit-Mickey/windows-disable-update](https://github.com/Hit-Mickey/windows-disable-update), [Aetherinox/pause-windows-updates](https://github.com/Aetherinox/pause-windows-updates) | Long update pauses |
| [Maimer/update-active-hours](https://github.com/Maimer/update-active-hours), [TechTank/AlwaysActiveHours](https://github.com/TechTank/AlwaysActiveHours) | Moving Active Hours |
| [SCUR0/PowerShell-Scripts](https://github.com/SCUR0/PowerShell-Scripts) | Permissions of the restart task |
| [ChrisTitusTech/winutil](https://github.com/ChrisTitusTech/winutil), [Armindus/SUD-optimizer](https://github.com/Armindus/SUD-optimizer) | Update policies |

---

<div align="center">

Made by **Juan Ignacio Peralta** ([grapako](https://github.com/grapako)), with the assistance of Gemini Neon (High) and Claude Opus 5.6 (High).

[MIT License](LICENSE) • No warranty

</div>
