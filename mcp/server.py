"""Hyper-V kit MCP utility: lets an AI session build and check Windows 11 lab VMs through this kit.

Thin wrapper. Every tool runs mcp\\Backend.ps1 once (Windows PowerShell 5.1, not elevated) and returns its JSON.
RULES live in Backend.ps1's header: nothing deletes, reverts or stops a VM; new_vm and checkpoint_vm need confirm.
Run: python mcp\\server.py   (stdio; pip install -r requirements.txt first)
"""
import json
import time
import os
import subprocess
import tempfile

from mcp.server.mcpserver import Image, MCPServer   # mcp 2.x name for FastMCP

POWERSHELL = r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
BACKEND = os.path.join(os.path.dirname(os.path.abspath(__file__)), "Backend.ps1")

mcp = MCPServer(
    "hyperv-kit",
    instructions=(
        "Hyper-V kit: Windows 11 lab VMs on this PC, built by this kit. "
        "Start with list_vms. new_vm, checkpoint_vm, prep_base and protect_vm return a PREVIEW unless confirm=true: "
        "show the preview to the user and pass confirm=true only after they say yes. A build takes 1-3 hours on its "
        "own: follow it with wait_for_build (call it again while finished=false; never write your own polling loop), "
        "then run verify_vm and report its lines, including any 'not checked'. "
        "A VM whose 'protected' field is not empty must NOT be reverted, reset or deleted by any means, and a "
        "checkpoint listed in checkpointsOlderThanLastUpdate loses installed updates if restored: ask the user first. "
        "When a VM is off, restarted or changed and you do not know why, read get_vm_events before guessing. "
        "This utility never deletes a VM and never turns one off hard; ask the user to do those. "
        "restore_checkpoint throws away work in the VM: preview it, show the user, and pass confirm=true only after "
        "they say yes to that VM and that checkpoint. A VM with a protect mark is refused. "
        "To work a console screen: screenshot_vm, then send_keys / click_vm, then screenshot_vm again. "
        "Never type a password or other secret with send_keys; ask the user to type it. "
        "stop_vm (an orderly shutdown) needs the user's yes: other sessions may be using the VM. "
        "Move files with copy_to_vm / copy_from_vm, not by pasting content through run_in_vm. "
        "run_in_vm and verify_vm work only on running VMs this kit built (builtByKit=true)."
    ),
)


def _run(tool: str, args: dict, timeout: int) -> str:
    """Runs one backend tool. Arguments travel in a temp JSON file so no quoting is involved."""
    fd, path = tempfile.mkstemp(prefix="hvkit-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(args, f)
        p = subprocess.run(
            [POWERSHELL, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
             "-File", BACKEND, "-Tool", tool, "-ArgsFile", path],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout,
        )
        out = (p.stdout or "").strip()
        if out:
            return out
        return json.dumps({"error": (p.stderr or "no output from the backend").strip()[:2000], "tool": tool})
    except subprocess.TimeoutExpired:
        return json.dumps({"error": f"{tool} did not finish in {timeout} seconds.", "tool": tool})
    finally:
        try:
            os.remove(path)
        except OSError:
            pass


@mcp.tool()
def list_vms(details: bool = False) -> str:
    """List every Hyper-V VM on this PC. Default is one short row each: state, protect mark, built by this kit or
    not, IP, update status, CPU, RAM (assigned and in use) and disk read/write MB/s and IOPS as of this moment
    (running VMs only; one snapshot, not an average), plus the host's CPU and free RAM, how many checkpoints and the newest, and how many checkpoints are older than the last
    installed update. details=true adds size, notes, base disk and every checkpoint for all VMs; for one VM use
    get_build_status instead. Read-only."""
    return _run("list_vms", {"details": details}, 90)


@mcp.tool()
def measure_vms(seconds: int = 15, vm: str = "") -> str:
    """CPU, RAM in use and disk read/write/IOPS of running VMs watched over `seconds` (4-60): average and peak,
    plus host CPU. Use it to answer "what is busy" or to compare before and after a change; list_vms is only one
    instant. vm limits it to one VM. Read-only."""
    return _run("measure_vms", {"seconds": seconds, "vm": vm}, 180)


@mcp.tool()
def get_storage(vm: str = "") -> str:
    """Disk space: free GB per drive on this PC, and per VM the size of its disk files (checkpoints included), the
    shared base disk it depends on, and how many files and checkpoints it has. Use it before a build or checkpoint
    and when a drive is filling up. It deletes nothing; removing a checkpoint stays with the user. Read-only."""
    return _run("get_storage", {"vm": vm}, 180)


@mcp.tool()
def get_build_status(vm: str, log_lines: int = 15) -> str:
    """Progress of one VM's build: update-loop status and round, apps, first sign-in, domain join, plus the last
    lines of the build logs inside the VM (LabSettings, WULoop, Apps, FirstSignIn). Logs are read only when the VM
    is running and was built by this kit; otherwise logsNote says why not. Read-only."""
    return _run("get_build_status", {"vm": vm, "log_lines": log_lines}, 120)


@mcp.tool()
def new_vm(name: str = "", size: str = "Medium", profile: str = "standard", no_apps: bool = False,
           confirm: bool = False) -> str:
    """Build a new patched Windows 11 Pro VM (workgroup, or domain-joined if config.json names a domain) with the kit. confirm=false (default) returns the plan
    only: name (blank = next free name from the configured prefix), size (Small 2 vCPU/8 GB, Medium 4/16, Large 8/32), profile (which
    apps: standard, tools, ai, bare; list_profiles explains them), base disk, free space, problems. confirm=true STARTS THE BUILD: it creates a VM (and, for a domain, an AD computer account) and runs 1-3 hours.
    Pass confirm=true only after the user has seen the preview and said yes, with the exact name from the preview."""
    return _run("new_vm", {"name": name, "size": size, "profile": profile, "no_apps": no_apps, "confirm": confirm}, 90)


@mcp.tool()
def verify_vm(vm: str, profile: str = "") -> str:
    """Check a built VM from the inside and return pass / fail / not checked per line: domain joined, update loop
    finished, Microsoft Update on, no pending updates, no reboot pending, SSMS / PowerShell 7 / Git / Notepad++
    installed, black background. Read-only; takes up to a few minutes (it searches Windows
    Update). The VM must be running and built by this kit. Report 'not checked' lines as not checked, never as ok."""
    return _run("verify_vm", {"vm": vm, "profile": profile}, 360)


@mcp.tool()
def run_in_vm(vm: str, script: str, timeout_seconds: int = 120) -> str:
    """Run PowerShell text inside a running kit-built VM as its LocalAdmin (PowerShell Direct, Windows PowerShell
    5.1, elevated, no desktop). Returns the output as text (cut at 20,000 characters) and any errors. No preview:
    the script is what runs, so keep it to the lab VM and never use it to stop, wipe or reset the machine unless
    the user asked for exactly that. timeout_seconds 5-600."""
    return _run("run_in_vm", {"vm": vm, "script": script, "timeout_seconds": timeout_seconds},
                max(5, min(int(timeout_seconds), 600)) + 60)


@mcp.tool()
def checkpoint_vm(vm: str, name: str, confirm: bool = False) -> str:
    """Take a named checkpoint of a VM. confirm=false (default) previews (VM state, existing checkpoints);
    confirm=true takes it. Refuses a name the VM already has. This utility never restores or deletes checkpoints."""
    return _run("checkpoint_vm", {"vm": vm, "name": name, "confirm": confirm}, 300)


@mcp.tool()
def list_profiles() -> str:
    """The build profiles new_vm accepts: name, what it is for, and the apps it installs. Read-only."""
    return _run("list_profiles", {}, 30)


@mcp.tool()
def copy_to_vm(vm: str, host_path: str, guest_path: str, overwrite: bool = False) -> str:
    """Copy ONE file from this PC into a running kit-built VM (for example an installer to test). guest_path is the
    full file path inside the VM, like C:\\Temp\\setup.exe; missing folders are created. Refuses to replace an
    existing file unless overwrite=true. For a folder, zip it first."""
    return _run("copy_to_vm", {"vm": vm, "host_path": host_path, "guest_path": guest_path, "overwrite": overwrite}, 600)


@mcp.tool()
def copy_from_vm(vm: str, guest_path: str) -> str:
    """Copy ONE file out of a running kit-built VM (a log, a report, a screenshot) to this PC. It always lands in a
    temp folder for that VM and the result gives the full path; up to 1 GB. For a folder, zip it inside the VM
    first with run_in_vm."""
    return _run("copy_from_vm", {"vm": vm, "guest_path": guest_path}, 600)


@mcp.tool()
def start_vm(vm: str) -> str:
    """Start (or resume) a VM that is off or saved. No preview: starting is safe and easy to undo. Windows needs a
    minute or two before run_in_vm answers."""
    return _run("start_vm", {"vm": vm}, 180)


@mcp.tool()
def stop_vm(vm: str, confirm: bool = False) -> str:
    """Shut a VM down in an orderly way (Windows shutdown, never a hard turn-off). confirm=false previews: state,
    protect mark, update status. Refuses while the VM is in its update loop. Pass confirm=true only after the user
    says yes: another session may be using the VM, and unsaved work in a signed-in session can be lost."""
    return _run("stop_vm", {"vm": vm, "confirm": confirm}, 420)


def _with_shot(vm: str, out: str, screenshot: bool):
    """After console input, attach a picture of the screen taken 1.5 seconds later, so the caller always sees
    what the input did (and what has the focus before the next input)."""
    if not screenshot or '"error"' in out[:40]:
        return out
    time.sleep(1.5)
    shot = _run("screenshot_vm", {"vm": vm}, 90)
    try:
        info = json.loads(shot)
        return [out, Image(path=info["file"])]
    except (ValueError, KeyError):
        return out


@mcp.tool()
def restore_checkpoint(vm: str, name: str, confirm: bool = False) -> str:
    """Put a kit-built VM back to one of its checkpoints. confirm=false previews: the checkpoint's date, newer
    checkpoints, the protect mark and what is lost. Refuses a VM with a protect mark or a running update loop.
    With confirm=true it first takes a 'Before restore ...' checkpoint (so the restore can be undone), then
    restores. Pass confirm=true ONLY after the user says yes to this VM and this checkpoint: other sessions may be
    using the VM."""
    return _run("restore_checkpoint", {"vm": vm, "name": name, "confirm": confirm}, 600)


@mcp.tool()
def send_keys(vm: str, text: str = "", keys: list[str] | None = None, screenshot: bool = True):
    """Type on the console keyboard of a running kit-built VM, like Virtual Machine Connection. text (plain
    characters, up to 500) is typed first, then each entry of keys in order: Enter, Tab, Esc, Space, Backspace,
    Delete, Up/Down/Left/Right, Home, End, PageUp, PageDown, Win, F1-F12, a letter or digit, a combination such as
    Alt+F4, Ctrl+Shift+Esc or Win+R, or CtrlAltDel. It types into whatever has the focus, so take a screenshot_vm
    first and another after. NEVER type a password or other secret: ask the user to type it."""
    return _with_shot(vm, _run("send_keys", {"vm": vm, "text": text, "keys": keys or []}, 120), screenshot)


@mcp.tool()
def click_vm(vm: str, x: int, y: int, button: str = "left", double: bool = False, screenshot: bool = True):
    """Move the console mouse of a running kit-built VM to a point and click. x and y are positions in the
    1280x720 screenshot_vm picture (scaled to the VM's real screen for you). button: left, right, or none to
    move only. Take a screenshot_vm first to find the point and another after to see the result."""
    return _with_shot(vm, _run("click_vm", {"vm": vm, "x": x, "y": y, "button": button, "double": double}, 60), screenshot)


@mcp.tool()
def update_vm(vm: str, confirm: bool = False) -> str:
    """Bring an EXISTING running kit-built VM up to date: puts the kit's current update loop in it and starts it
    (Windows + Microsoft updates, several rounds and reboots, often 30-90 minutes). Apps are not reinstalled.
    confirm=false previews and counts the updates pending now. Pass confirm=true only after the user says yes: the
    VM reboots, which interrupts anyone working in it. Follow it with wait_for_build, then verify_vm."""
    return _run("update_vm", {"vm": vm, "confirm": confirm}, 420)


@mcp.tool()
def apply_profile(vm: str, profile: str = "standard", confirm: bool = False) -> str:
    """Install the apps of a build profile in an EXISTING running kit-built VM (list_profiles names them), using
    the same installers and script a new build uses. Apps already there are left alone. confirm=false
    previews what is there, what would be installed and the copy size. With confirm=true it runs in the
    background: watch appsStatus in get_build_status, then restart the VM and run verify_vm."""
    return _run("apply_profile", {"vm": vm, "profile": profile,
                                  "confirm": confirm}, 1500)


@mcp.tool()
def wait_for_vm(vm: str, timeout_seconds: int = 180) -> str:
    """Wait until Windows inside a kit-built VM answers (after start_vm, restore_checkpoint or a reboot), up to
    timeout_seconds (10-540). Use this instead of sleeping or retrying run_in_vm. Read-only."""
    return _run("wait_for_vm", {"vm": vm, "timeout_seconds": timeout_seconds}, 600)


@mcp.tool()
def check_kit() -> str:
    """Health check of the kit on this PC before a build: base disk age, scheduled tasks, free space, app
    cache for every profile, hidden control characters and parse errors in the kit scripts, leftover build
    request, saved sign-ins without a VM. Checks no VM, builds nothing, changes nothing."""
    return _run("check_kit", {}, 120)


@mcp.tool()
def wait_for_build(vm: str, timeout_seconds: int = 300) -> str:
    """Wait for a VM build to finish instead of polling. Blocks up to timeout_seconds (10-540) and returns as soon as
    the build is finished (updates done, the update loop gave up, or the build FAILED), with every change it saw on
    the way: VM state, build phase (copying disk, adding apps, VM started ...) and update status. finished=false
    means it is still building: call again. Works before the VM exists. Read-only."""
    t = max(10, min(int(timeout_seconds), 540))
    return _run("wait_for_build", {"vm": vm, "timeout_seconds": t}, t + 60)


@mcp.tool()
def prep_base(confirm: bool = False) -> str:
    """Refresh the patched base disk new VMs start from. confirm=false (default) reports the newest base disk, the
    last Microsoft update day, whether the base is behind it, and whether a refresh is already running.
    confirm=true starts the refresh (the kit's "Prep Win11 Base" task): it downloads the newest Windows + .NET updates and
    bakes a new base disk, 30-60 minutes, touching no VM. Do this BEFORE new_vm when the preview says the base is
    behind: a build from a stale base spends up to an hour on Windows Update."""
    return _run("prep_base", {"confirm": confirm}, 90)


@mcp.tool()
def protect_vm(vm: str, reason: str = "", days: int = 7, remove: bool = False, confirm: bool = False) -> str:
    """Mark a VM 'do not revert, reset or delete' (or remove the mark with remove=true). The mark is a line in the
    VM's Notes, so every session's list_vms and Hyper-V Manager show it; it runs out after `days` (1-90, default 7).
    reason: who said so and why, e.g. 'user 12-09: just took an hour of updates'. confirm=false previews.
    It is a warning for people and AI sessions, not a lock. Set one whenever the user says not to revert a VM;
    remove one only when the user says so."""
    return _run("protect_vm", {"vm": vm, "reason": reason, "days": days, "remove": remove, "confirm": confirm}, 60)


@mcp.tool()
def get_vm_events(vm: str, hours: int = 24) -> str:
    """What Hyper-V recorded for one VM in the last `hours` (1-720): started, shut down by the guest, turned off,
    saved, reset, checkpoint taken or applied, errors. Use it when a VM is unexpectedly off, restarted or rolled
    back. It shows what happened and when, not always who asked for it. Read-only."""
    return _run("get_vm_events", {"vm": vm, "hours": hours}, 120)


@mcp.tool()
def screenshot_vm(vm: str):
    """A picture of a running VM's console screen (1280x720 PNG), so you can see a stuck setup screen, an error box
    or the sign-in screen without Remote Desktop. Returns the image and the path of the saved file. With nobody
    signed in at the console it shows the lock screen even if someone is working over Remote Desktop. Read-only."""
    out = _run("screenshot_vm", {"vm": vm}, 90)
    try:
        info = json.loads(out)
    except ValueError:
        return out
    if "file" not in info:
        return out
    return [out, Image(path=info["file"])]


if __name__ == "__main__":
    mcp.run()
