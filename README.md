# WinUpdateGuard

A PowerShell tool that stops Windows 10 and 11 from restarting by themselves after an update, without turning updates off.

You install updates as usual and restart when you choose. It can also change how Windows Update, Microsoft Store and Windows Defender update, but that is optional.

## Before you use it

- It lowers the chance of an automatic restart. **It cannot guarantee that Windows will never restart.**
- An update that needs a restart does not protect you until you restart.
- It has been tested on **one PC**, with Windows 10 Pro 22H2. Windows 11 and Home editions are untested.
- It changes system settings and needs administrator rights.

## Install

1. Select **Code > Download ZIP** and extract it to the folder where you want to keep it.
2. Double-click `Launch-WinUpdateGuard.bat` and accept the administrator prompt.

There is nothing else to install. It uses Windows PowerShell 5.1, which comes with Windows.

## Use

1. Choose **[1] Quick Setup**, read the screen and type `YES`.
2. Choose **[2]** to see the result. It starts like this:

```text
CAN WINDOWS RESTART THIS PC BY ITSELF?
  All the blocks this tool knows are on. It is not an absolute guarantee.
```

The rest of the menu:

| Option | Purpose |
|---|---|
| [3] to [6] | Change Windows Update, restart protection, Store or Defender separately |
| [7] | Turn updates on for a while, then return to the previous setting |
| [8] | See what the tool changed |
| [9] | Return to the settings this PC had before |

Every option shows what it will change, the risks and how to undo it before asking for confirmation.

## What it changes

Quick Setup:

- **Keeps the current time inside Active Hours**, when Windows avoids restarting for updates. Windows limits them to 18 hours, so an hourly task moves them.
- **Turns off four Windows restart tasks**: `Reboot`, `Reboot_AC`, `Reboot_Battery` and `USO_UxBroker`. The hourly task turns them off again if Windows turns them on.
- **Tries to stop Windows from editing** the three `Reboot` tasks. Not every PC accepts this. If it fails, the hourly task still runs.
- **Sets the Windows Update restart policies.** Windows may ignore some of them, mainly on Windows 11 and Home.

It adds two things to your PC:

- A scheduled task, `WinUpdateGuard Active Hours Keeper`, which runs as SYSTEM.
- A file, `WinUpdateGuard_Data.json`, in the tool's folder, with your previous settings and the history.

The tool does not send data anywhere.

## Uninstall

Choose **[9]**, check that it ends in `[OK]`, and delete the folder.

## Known limitations

- **Keep `WinUpdateGuard_Data.json`.** Without it, the tool cannot undo its changes.
- That file only works on the PC that created it. For another PC, download the tool again.
- On work or school PCs, your organization's policies may override these settings.
- Use [9] before a major Windows upgrade and run Quick Setup again afterwards.
- Your antivirus may warn you, because the tool changes update settings and creates a SYSTEM task. You can read the code before running it.

## Problems and suggestions

Open an [issue](https://github.com/grapako/WinUpdateGuard/issues). Include your Windows version and the text shown by option [2]. Remove your PC and user names first.

Results from Windows 11 and Home are especially useful.

## Related projects

These projects cover parts of the same problem and were used as references:

- [SCUR0/PowerShell-Scripts](https://github.com/SCUR0/PowerShell-Scripts): permissions of the restart task
- [Maimer/update-active-hours](https://github.com/Maimer/update-active-hours) and [TechTank/AlwaysActiveHours](https://github.com/TechTank/AlwaysActiveHours): moving Active Hours
- [tsgrgo/windows-update-disabler](https://github.com/tsgrgo/windows-update-disabler): disabling the update services
- [Hit-Mickey/windows-disable-update](https://github.com/Hit-Mickey/windows-disable-update) and [Aetherinox/pause-windows-updates](https://github.com/Aetherinox/pause-windows-updates): long update pauses
- [ChrisTitusTech/winutil](https://github.com/ChrisTitusTech/winutil) and [Armindus/SUD-optimizer](https://github.com/Armindus/SUD-optimizer): update policies

## Author and license

Juan Ignacio Peralta ([grapako](https://github.com/grapako)). Written with the assistance of Gemini Neon (High) and Claude Opus 5.6 (High).

[MIT License](LICENSE). No warranty.
