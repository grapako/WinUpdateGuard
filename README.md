# WinUpdateGuard

**Keep Windows updates on. Stop Windows from restarting your PC without asking.**

WinUpdateGuard is an interactive PowerShell tool for Windows 10 and 11. It controls four things separately: Windows Update, automatic restarts, Microsoft Store updates and Windows Defender definition updates.

It was written after a PC that must stay on restarted by itself at 03:54 to finish an update.

> [!WARNING]
> No setting can guarantee that Windows will never restart. This tool turns off the automatic triggers it knows about and tells you which ones are off. An update that needs a restart does not protect you until you restart, so do it when it suits you.

## Quick start

1. Download this repository (**Code > Download ZIP**) and extract it.
2. Keep the folder where you want it: the tool saves its data file there. Double-click `Launch-WinUpdateGuard.bat` and accept the administrator prompt.
3. Choose **[1] Quick Setup**, read the screen and type `YES`.
4. Choose **[2]** to check the result. The first line answers: *Can Windows restart this PC by itself?*

To undo everything, choose **[9]**.

## Menu

| Option | What it does |
|---|---|
| **[1] Quick Setup** (recommended) | Blocks automatic restarts first. Only if that is verified, returns updates to how they worked before the tool. |
| **[2] Full status, explained** | Says what each item is and what its current value means, and shows who caused the last restarts. Changes nothing. |
| **[3] Windows Update** | Notify only, long pause, everything off, or Windows default. |
| **[4] Restart protection** | Standard, Strict, or remove it. |
| **[5] Microsoft Store** | Manual or automatic app updates. |
| **[6] Windows Defender** | Fewer automatic definition checks, update now, or default. |
| **[7] Manual update session** | Turns updates on for a while, with restart protection, and then returns them to their previous state. |
| **[8] History** | What the tool did, and whether something else changed those settings. |
| **[9] Restore** | Returns this PC to its original state. |

Before every change, the tool says what it will do, the risks, and how to undo it.

## How it blocks restarts

- **24-hour Active Hours.** Windows does not restart for updates during Active Hours, but [allows 18 hours at most](https://learn.microsoft.com/windows/deployment/update/waas-restart). A scheduled task moves that window every hour, so the current time is always inside it.
- **Restart tasks off.** Disables the `Reboot`, `Reboot_AC`, `Reboot_Battery` and `USO_UxBroker` tasks of the Windows Update Orchestrator.
- **Hourly check** (Strict and Quick Setup). Turns those tasks off again if Windows turned them on.
- **Permission lock** (Strict and Quick Setup). Stops Windows from editing the restart tasks. The tool first tries the lock on a harmless task of its own and uses it only if Windows can still read the tasks. If not, the hourly check does the work alone.
- **Restart policies.** Sets the Windows Update restart policies. Microsoft documents some of them only for scheduled installs, and calls them legacy and not applicable to Windows 11, so the tool does not rely on them alone.

## What it leaves on your PC

- **One scheduled task**, `WinUpdateGuard Active Hours Keeper`, only while restart protection is on. It runs every hour as SYSTEM. Its command is stored inside the task, not in a file that other programs could edit.
- **One data file**, `WinUpdateGuard_Data.json`, in the tool's own folder. It holds your original settings, which are needed to undo the changes, and the history. **Do not delete it while protection is on.** If you move the tool, move this file with it.

It installs nothing else and sends nothing over the network.

The data file belongs to one PC. To use the tool on another PC, copy only `WinUpdateGuard.ps1` and `Launch-WinUpdateGuard.bat`.

**To uninstall:** choose **[9]**, then delete the tool's folder.

## Good to know

- **Turning all updates off** ([3] > Strict Hard Lock) also stops Microsoft Store updates, because the Store uses the Windows Update service. You do not need it to block restarts.
- **`[OK]` means verified.** The tool reads every change back. If a step fails, it prints `[INCOMPLETE]` and names it.
- **Use of SYSTEM.** Windows does not let administrators disable some restart tasks. In that case, and only where the confirmation screen says so, the tool runs Windows' own `schtasks.exe` once as SYSTEM through a temporary task that it then deletes.
- **Antivirus.** Tools that change update settings and create SYSTEM tasks may trigger a warning. The code is plain text, so you can read it first.
- **Work or school PCs.** Your organization's policies can override these settings. Ask your administrator first.
- **Major Windows upgrades.** Choose **[9]** before the upgrade and apply the protection again afterwards.

## Compatibility

| System | Status |
|---|---|
| Windows 10 Pro 22H2 | Quick Setup, restart protection and updates-off mode used on a real PC |
| Windows 11, and Home editions | Designed for them, **not tested yet**. They may ignore the policies; Active Hours and restart tasks still apply. |

Requires Windows PowerShell 5.1, included in Windows. It is written to work in any display language, because it uses system identifiers instead of translated names. Reports from other systems are welcome in **Issues**.

## Credits and related projects

These projects explored parts of the problem first:

| Project | Related idea |
|---|---|
| [SCUR0/PowerShell-Scripts](https://github.com/SCUR0/PowerShell-Scripts) (`Disable-UpdateReboot.ps1`) | Changing the permissions of the Update Orchestrator restart task |
| [Maimer/update-active-hours](https://github.com/Maimer/update-active-hours) and [TechTank/AlwaysActiveHours](https://github.com/TechTank/AlwaysActiveHours) | Moving Active Hours with a scheduled task |
| [tsgrgo/windows-update-disabler](https://github.com/tsgrgo/windows-update-disabler) | Disabling the update services, and turning them on temporarily for the Store |
| [Hit-Mickey/windows-disable-update](https://github.com/Hit-Mickey/windows-disable-update) | Long pauses through `FlightSettingsMaxPauseDays` and the pause dates |
| [Aetherinox/pause-windows-updates](https://github.com/Aetherinox/pause-windows-updates) | Pausing updates until a distant date |
| [ChrisTitusTech/winutil](https://github.com/ChrisTitusTech/winutil) and [Armindus/SUD-optimizer](https://github.com/Armindus/SUD-optimizer) | Windows Update policies with a way back to the default |

**What WinUpdateGuard focuses on:** it treats restarts and updates as separate problems, so you can block the first and keep the second. It combines several restart blocks, checks each one, explains every setting in plain words, and restores the original values of your PC rather than generic defaults.

## Author

Juan Ignacio Peralta / [grapako](https://github.com/grapako). Developed with the assistance of Gemini Neon (High) and Claude Opus 5.6 (High).

## License

[MIT](LICENSE). Use it at your own risk: it changes system settings and comes with no warranty.
