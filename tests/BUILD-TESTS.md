# Build tests

`Test-Kit.ps1` checks the logic. Only a real build shows that the kit works. Run these before a release that
changes how VMs are built. Each takes 1 to 3 hours and makes a VM you delete afterward.

| # | Test | Pass when |
|---|---|---|
| 1 | Workgroup build, default settings, `standard` profile | `verify_vm` passes (pending updates may be listed); Defender, firewall and UAC are on; the `.rdp` file or the VM's IP address connects |
| 2 | Second build right after test 1 | It reuses the base disk and downloads no updates |
| 3 | Domain build (`Domain` set) | The VM is in the domain and your domain user is a local administrator |
| 4 | `ai` profile | Claude and Claude Code are there after the first sign-in |
| 5 | All four lab settings turned on | Each protection is off in the VM |
| 6 | `Register-Win11Tasks.ps1`, then `new_vm` from your AI assistant | The build starts with no prompt; without administrator rights you cannot edit a script or `config.json` |
| 7 | `Remove-Win11Vm.ps1` on a test VM | The VM and its folder are gone, base disks are still there |
| 8 | Download the release zip | `Get-AuthenticodeSignature` says Valid for every `.ps1` |
