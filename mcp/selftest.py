r"""Self-test for the hyperv-kit MCP utility: read-only and preview calls only.
It builds nothing, starts or stops nothing, restores nothing and types nothing.
Run:  python mcp\selftest.py              quick set, under two minutes
      ... selftest.py --full                   every check (several minutes)
      ... selftest.py storage measure          only the checks whose name has one of these words
list_vms always runs: the other checks pick their VMs from it.
"""
import asyncio
import json
import sys
import time

import server

results = []


def check(name, fn):
    start = time.time()
    try:
        ok, detail = fn()
    except Exception as e:  # a crash is a failed line, not a failed run
        ok, detail = False, f"{type(e).__name__}: {e}"
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}  [{time.time() - start:.0f}s]", flush=True)


def J(out):
    return json.loads(out if isinstance(out, str) else out[0])


vms = {}


def t_tools():
    n = len(asyncio.run(server.mcp.list_tools()))
    return n >= 25, f"{n} tools"


def t_list():
    d = J(server.list_vms())
    for v in d["vms"]:
        vms[v["name"]] = v
    return len(vms) > 0 and all("state" in v for v in vms.values()), f"{len(vms)} VMs on {d['host']}"


def t_profiles():
    names = [p["name"] for p in J(server.list_profiles())["profiles"]]
    return {"standard", "tools", "ai", "bare"} <= set(names), ", ".join(names)


def t_kit():
    d = J(server.check_kit())
    bad = [c["check"] for c in d["checks"] if c["status"] == "fail"]
    return d["verdict"] != "FAIL", d["verdict"] + (": " + "; ".join(bad) if bad else "")


def t_new_preview():
    d = J(server.new_vm(size="Small", profile="tools"))
    return d.get("started") is False and "Preview only" in d.get("next", ""), f"{d.get('name')} previewed, not started"


def t_bad_profile():
    d = J(server.new_vm(profile="no-such-profile"))
    return "error" in d, "refused" if "error" in d else "NOT refused"


def t_bad_name():
    d = J(server.get_build_status("bad name!"))
    return "error" in d, "refused" if "error" in d else "NOT refused"


def t_prep_preview():
    d = J(server.prep_base())
    return d.get("started") is False, f"base {d.get('newestBase')}, behind={d.get('behind')}"


def _kit_vm(running):
    for n, v in vms.items():
        if v["builtByKit"] and (v["state"] == "Running") == running:
            return n
    return None


def _non_kit():
    for n, v in vms.items():
        if not v["builtByKit"]:
            return n
    return None


def t_non_kit():
    n = _non_kit()
    if not n:
        return True, "no VM outside the kit to try (skipped)"
    d = J(server.run_in_vm(n, "hostname"))
    return "error" in d, f"{n} refused" if "error" in d else f"{n} NOT refused"


def t_status():
    n = _kit_vm(True) or _kit_vm(False)
    if not n:
        return True, "no VM built by this kit yet (skipped)"
    d = J(server.get_build_status(n, 3))
    return d.get("name") == n or d.get("vm") == n, f"{n}: {d.get('state')}, {d.get('updateStatus') or 'no update status'}"


def t_stop_preview():
    n = _kit_vm(True)
    if not n:
        return True, "no running kit VM (skipped)"
    d = J(server.stop_vm(n))
    still = J(server.get_build_status(n, 0)).get("state")
    return d.get("stopped") is False and still == "Running", f"{n} previewed, still {still}"


def t_restore_refusals():
    n = _kit_vm(True) or _kit_vm(False)
    if not n:
        return True, "no VM built by this kit yet (skipped)"
    d = J(server.restore_checkpoint(n, "no such checkpoint"))
    return "error" in d, f"{n}: unknown checkpoint refused" if "error" in d else "NOT refused"


def t_protect_blocks():
    for n, v in vms.items():
        if v["builtByKit"] and v["protected"] and v["checkpoints"]:
            d = J(server.restore_checkpoint(n, v["newestCheckpoint"].rsplit(" (", 1)[0], True))
            return d.get("restored") is False and "protect" in d.get("next", ""), f"{n}: restore refused by its protect mark even with confirm"
    return True, "no protected VM with a checkpoint (skipped)"


def t_measure():
    d = J(server.measure_vms(6))
    ok = d["samples"] >= 2 and all(v["cpuPercentOfHost"] for v in d["vms"])
    return ok, f"{len(d['vms'])} running VMs, {d['samples']} samples"


def t_storage():
    d = J(server.get_storage())
    bad = [p for v in d["vms"] for p in v["problems"]]
    free = ", ".join(f"{x['drive']} {x['freeGB']:.0f} GB free" for x in d["drives"])
    return not bad and len(d["vms"]) == len(vms), free + ("; " + bad[0] if bad else "")


def t_events():
    n = _kit_vm(True) or _kit_vm(False)
    if not n:
        return True, "no VM built by this kit yet (skipped)"
    d = J(server.get_vm_events(n, 24))
    return "events" in d, f"{n}: {d.get('count')} events in 24 h"


def t_apply_preview():
    n = _kit_vm(True)
    if not n:
        return True, "no running kit VM (skipped)"
    d = J(server.apply_profile(n, "tools"))
    return d.get("started") is False, f"{n}: would install {d.get('willInstall')}"


def t_keys_refused():
    n = _non_kit()
    if not n:
        return True, "no VM outside the kit to try (skipped)"
    d = J(server.send_keys(n, keys=["Shift"]))
    return "error" in d, f"{n} refused" if "error" in d else f"{n} NOT refused"


CHECKS = [("tools registered", t_tools), ("list_vms", t_list), ("list_profiles", t_profiles), ("check_kit", t_kit),
                 ("new_vm preview starts nothing", t_new_preview), ("new_vm refuses unknown profile", t_bad_profile),
                 ("bad VM name refused", t_bad_name), ("prep_base preview", t_prep_preview),
                 ("run_in_vm refuses a non-kit VM", t_non_kit), ("get_build_status", t_status),
                 ("stop_vm preview stops nothing", t_stop_preview), ("restore refuses unknown checkpoint", t_restore_refusals),
                 ("protect mark blocks a restore", t_protect_blocks), ("get_vm_events", t_events),
                 ("measure_vms", t_measure), ("get_storage", t_storage),
                 ("apply_profile preview", t_apply_preview), ("send_keys refuses a non-kit VM", t_keys_refused)]

# Left out of the quick set: the checks that take longest. Run them when you change what they cover.
SLOW = {"check_kit", "measure_vms", "apply_profile preview", "stop_vm preview stops nothing"}

args = [a.lower() for a in sys.argv[1:]]
words = [a for a in args if not a.startswith("--")]
skipped = []
for name, fn in CHECKS:
    wanted = (name == "list_vms" or any(w in name.lower() for w in words)) if words else ("--full" in args or name not in SLOW)
    if wanted:
        check(name, fn)
    else:
        skipped.append(name)
if skipped:
    print("NOT RUN: " + ", ".join(skipped))

print(f"\n{sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
