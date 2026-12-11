# Hyper-V Kit

**What it does:** Unattended, patched Windows 11 lab VMs on Hyper-V, with an MCP server for AI assistants.  
**Who it is for:** DBAs, developers and IT staff who build test machines.  
**Install:** unzip the download from the [Releases page](https://github.com/MikeBennyhoff/hyperv-kit/releases) into `D:\HyperVKit\Kit`; see [Set up](#set-up).  
**More:** [Free tools](https://bps-corp.com/Free/Tools). SQL Server audits, monitoring and AI tools: [Bennyhoff Products and Services](https://bps-corp.com).

Build patched Windows 11 Pro lab VMs on Hyper-V with one command, and let an AI assistant check and operate them
through MCP. PowerShell and Python, MIT license.

- **Hands-off builds:** patched base disk, unattended setup, apps, Windows Update until nothing is left, then a
  `Clean - patched` checkpoint.
- **Workgroup or domain:** works with no Active Directory; name your domain in `config.json` to join it instead.
- **MCP server:** 25 tools to list, measure, verify and drive VMs. Building, restoring, checkpoints and shutdown
  preview first; running a command, copying a file, starting a VM and console input act at once.
- **Safe by default:** Defender, the firewall and UAC stay on unless you turn them off yourself.

## You need
- Windows 11 Pro/Enterprise, or Windows Server, with Hyper-V and an **External** virtual switch
- A Windows 11 ISO from Microsoft, and the license to run the VMs you build
- 100 GB free or more
- For the MCP server: Python 3.11+ and your user in **Hyper-V Administrators**

## Set up
Everything lives in one folder, by default `D:\HyperVKit` (`C:\HyperVKit` if there is no D:). Unzip the release into
its `Kit` subfolder and run these from there:

```
D:\HyperVKit\
  Kit\       the scripts, config.json and saved sign-ins
  ISO\       your Windows 11 ISO
  Updates\   downloaded updates
  Apps\      app installers
  Base\      patched base disks
  VMs\       the virtual machines
```

`config.json` is edited from an elevated editor once the tasks are registered.

```powershell
Copy-Item .\config.example.json .\config.json
```

Edit `config.json`, put the ISO in `DataRoot\ISO`, then register the build tasks once from an **elevated** PowerShell:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Register-Win11Tasks.ps1
```

For the MCP server:

```powershell
pip install -r requirements.txt
```

```powershell
claude mcp add --scope user hyperv-kit -- python "$PWD\mcp\server.py"
```

Any MCP client that runs a local (stdio) server works the same way.

## Make a VM
Ask your assistant for a new VM, or run `New-Win11Vm.ps1` from an elevated PowerShell. A first build downloads
Windows updates and apps and can take a few hours; later builds reuse them.

The local account is `LocalAdmin`, with a random password saved encrypted in `secrets\` (readable only by your
Windows account on this PC). `Get-Win11VmPassword.ps1 -VMName W11-01` shows it.

## Profiles
`profiles.json`: `standard` (SSMS 22, PowerShell 7, Git, Notepad++), `tools`, `ai` (standard plus Claude and
Claude Code), `bare`. Building a VM downloads and installs these products; their own license terms apply.

## Settings
| Setting | Default | Meaning |
|---|---|---|
| `DataRoot` | the folder above `Kit`, else `D:\HyperVKit` | ISO, Updates, Apps, Base and VMs |
| `IsoPath` | newest `Win11*.iso` in `DataRoot\ISO` | Your Windows 11 ISO |
| `NamePrefix` | `W11-` | VMs are named `W11-01`, `W11-02`, ... |
| `SwitchName` | first External switch | |
| `Domain` | blank (workgroup) | Active Directory domain to join. The PC must be a member and you need the right to create computer accounts |
| `DisableDefender` | `false` | Turns Defender real-time scanning off and excludes `C:\` in the VM |
| `DisableFirewall` | `false` | Turns Windows Firewall off in the VM |
| `NoUacPrompts` | `false` | Admins in the VM get no UAC prompt |
| `NoDeviceEncryption` | `false` | Blocks automatic BitLocker device encryption in the VM |

The last four are lab shortcuts. Do not use them on a VM that holds real data or is exposed to a network you do
not trust.

## What every VM gets
Remote Desktop on, no sleep, minimum telemetry, ads and tips off, consumer apps removed (Xbox, Teams, Solitaire
and similar), a black desktop, file extensions shown.

## Known limit
After a build, Windows may still offer a newer feature version (for example 26H2), new Defender definitions, or ask
for a restart. `verify_vm` reports these as pending; the kit does not install a feature upgrade.

## Tests
`powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Kit.ps1` checks the logic in seconds. Real build
tests are listed in [tests/BUILD-TESTS.md](tests/BUILD-TESTS.md).

## Security
- `Register-Win11Tasks.ps1` lets you start a build with no UAC prompt. It locks the kit folder and `DataRoot` so
  that only administrators can change the scripts, settings, images and installers. **This is not a security
  boundary:** a program running as you can start a build, and an elevated task that runs as you can be influenced
  in other ways. If that matters, do not register; run `New-Win11Vm.ps1` elevated yourself.
- A workgroup VM's name may not resolve on your network. If the Remote Desktop file cannot connect, use the IP
  address that `list_vms` shows.
- The MCP server can run commands inside VMs this kit built. Give it only to an assistant you would trust with
  those VMs.
- In the zip on the Releases page, the PowerShell scripts are signed by Bennyhoff Products And Services LLC
  (the source in Git is not). Check one with
  `Get-AuthenticodeSignature .\New-Win11Vm.ps1`.

## Test status
The read-only and preview tools are tested. **Workgroup builds and the safe-by-default settings in this public
version have not yet been proven with a full build.** `python mcp\selftest.py` checks the tools without changing
anything.

No warranty. Try it on a PC where a mistake is cheap.
