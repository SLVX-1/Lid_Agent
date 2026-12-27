#!/usr/bin/env python3
"""Behaviour tests against a -D TESTING build and a stand-in pmset. Changes no system setting.
A few icons appear in the menu bar and one chime plays while it runs."""
import json, os, re, shutil, signal, socket, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = os.path.realpath(tempfile.mkdtemp())
APP = T + "/Lid Agent.app"; BIN = APP + "/Contents/MacOS/lidagent"
ORIG = dict(SleepDisabled=0, lowpowermode=1, powernap=1)
HOST = re.search(r'name = "(\w+)"', open(ROOT + "/Sources/HostAgent.swift").read())[1].lower()  # the agent whose hooks are installed
fails, procs = [], []

def sh(*a, **k): return subprocess.run(a, capture_output=True, text=True, **k)

def build():
    os.makedirs(APP + "/Contents/MacOS"); os.makedirs(APP + "/Contents/Resources")
    sdk = sh("xcrun", "--sdk", "macosx", "--show-sdk-path").stdout.strip()
    src = [f"{ROOT}/Sources/{f}" for f in os.listdir(ROOT + "/Sources")]
    subprocess.run(["swiftc", "-D", "TESTING", "-target", "arm64-apple-macos13.0", "-sdk", sdk, "-default-isolation", "MainActor",
                    "-Osize", "-whole-module-optimization", "-warnings-as-errors", *src, "-o", BIN], check=True)
    for f in os.listdir(ROOT + "/build/resources"): shutil.copy(f"{ROOT}/build/resources/{f}", APP + "/Contents/Resources")
    plist = open(ROOT + "/Tools/Info.plist").read().replace("local.lidagent.app", "local.lidagent.test")
    open(APP + "/Contents/Info.plist", "w").write(plist)
    subprocess.run(["codesign", "--force", "--sign", "-", APP], check=True, capture_output=True)
    # A program named like the host agent that runs a shell command, for the process lookup.
    open(T + "/c.c", "w").write("#include <stdlib.h>\nint main(int c,char**v){return system(v[1])>>8;}")
    subprocess.run(["cc", T + "/c.c", "-o", T + "/" + HOST], check=True)
    open(T + "/pmset", "w").write(f"""#!/usr/bin/env python3
import json, os, sys
H = os.environ["LIDAGENT_TEST_HOME"]; a = sys.argv[1:]; s = json.load(open(H + "/pm"))
if a == ["-g"]: print("System-wide power settings:\\n SleepDisabled\\t\\t%d" % s["SleepDisabled"])
elif a == ["-g", "custom"]:
    print("Battery Power:"); [print(" %s  %d" % (k, v)) for k, v in s.items() if k != "SleepDisabled"]
    print("AC Power:\\n lowpowermode 0\\n powernap 1")
else:
    k = a[1]; deny = open(H + "/deny").read().split() if os.path.exists(H + "/deny") else []
    open(H + "/log", "a").write(" ".join(a) + "\\n")
    if k in deny and not ("admin" not in deny and os.environ.get("ADMIN")): sys.exit(1)
    s["SleepDisabled" if k == "disablesleep" else k] = int(a[2])
    json.dump(s, open(H + "/pm~", "w")); os.rename(H + "/pm~", H + "/pm")
""")
    os.chmod(T + "/pmset", 0o755)

class Mac:
    """One isolated home folder with its own app instance."""
    n = 0
    def __init__(s, config="grace_seconds=2", scale="1", orig=ORIG):
        Mac.n += 1; s.h = f"{T}/{Mac.n}"; os.makedirs(s.h + "/s", 0o700); s.orig = dict(orig)
        s.write("pm", json.dumps(orig)); s.write("s/config.kv", "setup_done=1\n" + config + "\n"); s.battery()
        s.env = dict(os.environ, LIDAGENT_TEST_HOME=s.h, LIDAGENT_TEST_PMSET=T + "/pmset", LIDAGENT_TEST_TIMESCALE=scale)
    def write(s, f, t): open(f"{s.h}/{f}", "w").write(t)
    def read(s, f): return open(f"{s.h}/{f}").read() if os.path.exists(f"{s.h}/{f}") else None
    def battery(s, ac=0, pct=80, thermal=0): s.write("battery", f"ac={ac}\npct={pct}\nmah=3500\nthermal={thermal}\n")
    def cli(s, *a, stdin=None): return sh(BIN, *a, env=s.env, input=stdin if stdin is not None else "")
    def hook(s, verb, event, sid="S", **extra):
        return s.cli(verb, "--from-hook", event, "--agent", HOST, stdin=json.dumps(dict(session_id=sid, **extra))) if verb == "start" \
            else s.cli(verb, "--from-hook", event, stdin=json.dumps(dict(session_id=sid, **extra)))
    def ask(s, cmd):
        c = socket.socket(socket.AF_UNIX); c.settimeout(3)
        try:
            c.connect(s.h + "/s/ctl.sock"); c.sendall(json.dumps({"cmd": cmd}).encode()); c.shutdown(socket.SHUT_WR)
            out = b""
            while d := c.recv(65536): out += d
            return out.decode()
        except OSError: return ""
        finally: c.close()
    def ui(s):
        u = s.ask("ui"); return dict(re.findall(r"(\w+)=((?:\([^)]*\))|\S+)", u))
    def pm(s): return json.loads(s.read("pm"))
    def read_size(s, f): return os.path.getsize(f"{s.h}/{f}") if os.path.exists(f"{s.h}/{f}") else 0
    def pid(s): r = sh("lsof", "-t", s.h + "/s/app.lock").stdout.split(); return int(r[0]) if r else 0

def wait(f, secs=6):
    end = time.time() + secs
    while time.time() < end:
        try:
            if f(): return True
        except (ValueError, KeyError): pass
        time.sleep(0.04)
    return False

def ok(name, cond, info=""):
    print(("ok    " if cond else "FAIL  ") + threading.current_thread().name + ": " + name + ("" if cond else f"   {info}"), flush=True)
    if not cond: fails.append(name)

def sleeper(): p = subprocess.Popen(["/bin/sleep", "300"]); procs.append(p); return p
def nice(pid): return sh("ps", "-o", "pri=", "-p", str(pid)).stdout.strip()
GUARD = dict(SleepDisabled=1, lowpowermode=1, powernap=0)

def t_lifecycle():
    m = Mac(); t = time.time(); r = m.hook("start", "UserPromptSubmit"); cold = time.time() - t
    ok("start hook silent, exit 0", r.returncode == 0 and not r.stdout + r.stderr, r)
    ok(f"cold start fast ({cold:.2f}s)", cold < 1.9)
    ok("guard applied", wait(lambda: m.pm() == GUARD), m.pm())
    ok("only -a disablesleep and -b keys written", all(re.match(r"-a disablesleep|-b (lowpowermode|powernap) ", l) for l in m.read("log").splitlines()), m.read("log"))
    ok("snapshot 0600 in 0700", oct(os.stat(m.h + "/s/snapshot.kv").st_mode)[-3:] == "600" and oct(os.stat(m.h + "/s").st_mode)[-3:] == "700")
    a = sh("pmset", "-g", "assertions").stdout
    ok("idle-sleep assertion only", re.search(rf"pid {m.pid()}\(.*PreventUserIdleSystemSleep", a) and not re.search(rf"pid {m.pid()}\(.*Display", a))
    u = m.ui(); ok("template icon, 36x18, alpha 1", "menu" in u["image"] and u["template"] == "true" and "36.0, 18.0" in u["size"] and u["alpha"] == "1.0", u)
    t = time.time(); r = m.hook("done", "Stop", background_tasks=[]); ok(f"warm hook fast ({time.time()-t:.2f}s)", r.returncode == 0 and time.time() - t < 0.5)
    ok("icon fades out", wait(lambda: m.ui()["hidden"] == "true", 2), m.ui())
    ok("still guarding in grace", m.pm() == GUARD and m.pid())
    ok("quits by itself", wait(lambda: not m.pid(), 6)); ok("exact restore", m.pm() == m.orig, m.pm())
    ok("snapshot gone, config kept", m.read("s/snapshot.kv") is None and m.read("s/config.kv") is not None)

def t_subagents():
    m = Mac("grace_seconds=1"); m.hook("start", "UserPromptSubmit"); m.hook("start", "SubagentStart", agent_id="A1")
    m.hook("done", "Stop", background_tasks=[dict(id="x", agent_type="general")])
    s = m.ask("status"); ok("Stop with a running subagent keeps both", "s:S " in s and "s:S:A1" in s, s)
    m.hook("done", "SubagentStop", agent_id="A1"); ok("SubagentStop clears only itself", "s:S " in m.ask("status") and "A1" not in m.ask("status"))
    m.hook("start", "SubagentStart", agent_id="A2"); m.hook("done", "SessionEnd")
    ok("SessionEnd clears orphans", "session:" not in m.ask("status"), m.ask("status")); ok("quits after SessionEnd", wait(lambda: not m.pid()) and m.pm() == m.orig)
    m = Mac("grace_seconds=1"); m.hook("start", "UserPromptSubmit", "A"); m.hook("start", "UserPromptSubmit", "B"); m.hook("done", "Interrupt", "A")
    s = m.ask("status"); ok("Interrupt ends only its session", "s:A" not in s and "s:B" in s, s)
    m.hook("done", "Stop", "B"); ok("Stop without task list ends the session", "session:" not in m.ask("status")); wait(lambda: not m.pid())

def t_agents():
    m = Mac()
    for i, (l, shown) in enumerate([(HOST, HOST.title()), ("chatgpt", "ChatGPT"), ("gemini", "Gemini"), ("codex", "ChatGPT")]):
        m.cli("start", "--label", l, "--id", str(i)); ok(f"menu names {l}", shown in m.ask("energy").split("|")[1], m.ask("energy"))
    m.cli("done", "--id", "3"); m.cli("done", "--id", "1"); m.cli("done", "--id", "2"); ok("only the remaining agent is named", f"· {HOST.title()} active" in m.ask("energy"), m.ask("energy"))
    m.cli("restore"); ok("restore quits and restores", not m.pid() and m.pm() == m.orig)

def t_refcount():
    m = Mac("grace_seconds=1"); p = sleeper(); time.sleep(.1); n0 = nice(p.pid)
    m.cli("start", "--id", "a", "--pid", str(p.pid)); m.cli("start", "--id", "b", "--pid", str(p.pid))
    ok("shared pid counted twice, clamped", wait(lambda: f"pid {p.pid}: refcount=2 clamped=true" in m.ask("status")), m.ask("status")); n1 = nice(p.pid)
    m.cli("done", "--id", "a"); ok("stays clamped for the second session", "refcount=1 clamped=true" in m.ask("status") and nice(p.pid) == n1)
    m.cli("done", "--id", "b"); ok(f"clamp released (priority {n0}->{n1}->{nice(p.pid)})", n1 != n0 and nice(p.pid) == n0)
    m.cli("start", "--id", "c", "--pid", str(p.pid)); p.kill(); p.wait(); ok("process death ends its session", wait(lambda: not m.pid()) and m.pm() == m.orig)
    ok("dead pid ignored", m.cli("start", "--id", "d", "--pid", str(p.pid)).returncode == 0 and wait(lambda: not m.pid()) and m.pm() == m.orig)

def t_ancestor():
    m = Mac("grace_seconds=1")
    c = subprocess.Popen([T + "/" + HOST, f"echo '{{\"session_id\":\"Z\"}}' | '{BIN}' start --from-hook UserPromptSubmit --agent {HOST} --auto-pid; sleep 30"], env=m.env, start_new_session=True); procs.append(c)
    ok("hook finds the agent process", wait(lambda: f"pid={c.pid}" in m.ask("status")), m.ask("status")); app = m.pid()
    os.killpg(c.pid, signal.SIGHUP); c.wait(); ok("app survives SIGHUP of the terminal group", app and m.pid() == app)
    ok("killed agent ends the session", wait(lambda: not m.pid()) and m.pm() == m.orig)

def t_race():
    m = Mac("grace_seconds=0")
    for _ in range(4): m.hook("start", "UserPromptSubmit"); m.hook("done", "Stop")
    ok("rapid start/done settles", wait(lambda: not m.pid()) and m.pm() == m.orig, m.pm())
    m = Mac("grace_seconds=1")
    ps = [subprocess.Popen([BIN, "start", "--id", str(i), "--agent", HOST], env=m.env, stdin=subprocess.DEVNULL) for i in range(8)]
    [p.wait() for p in ps]; ok("8 parallel cold starts, one app, 8 sessions", m.ask("status").count("session:") == 8 and len(sh("lsof", "-t", m.h + "/s/app.lock").stdout.split()) == 1, m.ask("status"))
    m.cli("restore")

def t_run():
    m = Mac(); r = m.cli("run", "--label", "gemini", "--grace", "0", "--", "sh", "-c", "exit 7")
    ok("run passes the exit code", r.returncode == 7); ok("run ends cleanly", wait(lambda: not m.pid()) and m.pm() == m.orig)
    r = sh("sh", "-c", f"'{BIN}' run --grace 0 -- echo hi | cat", env=m.env, timeout=5); ok("no pipe held open", r.stdout == "hi\n"); wait(lambda: not m.pid())
    ok("run: missing command is 127", m.cli("run", "--", "nope-xyz").returncode == 127)

def t_battery():
    m = Mac(); m.battery(pct=20); m.cli("start", "--id", "a"); ok("no guarding at 20% on battery", wait(lambda: not m.pid(), 3) and m.pm() == m.orig)
    m.battery(pct=60); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.battery(pct=20); m.ask("poke"); ok("restores and quits when the battery gets low", wait(lambda: not m.pid(), 3) and m.pm() == m.orig)
    m.battery(ac=1, pct=10); m.write("log", ""); m.cli("start", "--id", "a"); wait(lambda: m.pm()["SleepDisabled"] == 1)
    ok("AC: sleep disabled, no -b writes", "-b" not in m.read("log") and m.pm()["SleepDisabled"] == 1, m.read("log"))
    m.battery(pct=60); m.ask("poke"); ok("unplug applies battery settings", wait(lambda: m.pm() == GUARD), m.pm()); m.cli("restore"); ok("exact after AC switch", m.pm() == m.orig)

def t_thermal():
    m = Mac("grace_seconds=30\nefficiency_mode=0", scale="0.03"); p = sleeper(); m.cli("start", "--id", "a", "--pid", str(p.pid))
    ok("Efficiency off: low power off", wait(lambda: m.pm() == dict(SleepDisabled=1, lowpowermode=0, powernap=1)), m.pm()); ok("icon at 60%", abs(float(m.ui()["alpha"]) - .6) < .01, m.ui())
    m.battery(thermal=2); m.ask("poke"); ok("hot: low power on, clamped", wait(lambda: m.pm()["lowpowermode"] == 1 and "clamped=true" in m.ask("status")))
    m.battery(thermal=0); m.ask("poke"); time.sleep(.5); ok("cooldown holds", m.pm()["lowpowermode"] == 1); ok("then releases", wait(lambda: m.pm()["lowpowermode"] == 0 and "clamped=false" in m.ask("status"), 4))
    m.battery(thermal=3); m.ask("poke"); ok("sustained critical restores and quits", wait(lambda: not m.pid(), 4) and m.pm() == m.orig, m.pm())

def t_toggles():
    m = Mac("grace_seconds=1\npermission_chime=0"); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.ask("toggle"); wait(lambda: m.pm()["lowpowermode"] == 0)
    m.cli("chime"); ok("chime off is silent", m.ui()["sound"] == "false"); m.cli("done", "--id", "a"); wait(lambda: not m.pid()); ok("restored after toggle", m.pm() == m.orig)
    c = m.read("s/config.kv"); ok("toggles persist OFF", "efficiency_mode=0" in c and "permission_chime=0" in c, c)
    m.cli("start", "--id", "b"); wait(lambda: m.pm()["lowpowermode"] == 0); ok("relaunch honours OFF", abs(float(m.ui()["alpha"]) - .6) < .01); m.ask("toggle")
    ok("back ON", wait(lambda: m.pm() == GUARD) and m.ui()["alpha"] == "1.0"); m.cli("restore"); ok("persists ON", "efficiency_mode=1" in m.read("s/config.kv"))
    m = Mac("grace_seconds=3"); m.cli("start", "--id", "a"); m.cli("chime", "--from-hook", stdin='{"notification_type":"idle_prompt"}'); ok("other notifications are silent", m.ui()["sound"] == "false")
    m.cli("chime", "--from-hook", stdin='{"notification_type":"permission_prompt"}'); ok("permission prompt chimes", m.ui()["sound"] == "true"); m.cli("restore")

def t_recovery():
    m = Mac("grace_seconds=1"); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); c = m.read("s/config.kv"); os.kill(m.pid(), signal.SIGKILL); time.sleep(.2)
    ok("crash leaves the snapshot", m.read("s/snapshot.kv") and m.pm() == GUARD); m.cli("start", "--id", "b"); wait(lambda: m.pm() == GUARD); m.cli("done", "--id", "b")
    ok("next run restores the true originals", wait(lambda: not m.pid()) and m.pm() == m.orig and m.read("s/config.kv") == c, m.pm())
    m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); os.kill(m.pid(), signal.SIGKILL); time.sleep(.2); r = m.cli("restore"); ok("CLI restore after a crash", r.returncode == 0 and m.pm() == m.orig, r)
    m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); os.kill(m.pid(), signal.SIGTERM); ok("SIGTERM restores", wait(lambda: not m.pid()) and m.pm() == m.orig)
    m = Mac("grace_seconds=1", orig=dict(ORIG, lowpowermode=0)); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.cli("restore"); ok("Low Power Mode off stays off", m.pm() == m.orig, m.pm())
    m = Mac("grace_seconds=1", orig=dict(SleepDisabled=0, powermode=2, powernap=1)); m.cli("start", "--id", "a"); wait(lambda: m.pm().get("powermode") == 1); m.cli("restore"); ok("High Power 2 comes back", m.pm() == m.orig, m.pm())

def t_early():
    # The session arrives before AppKit finishes launching; its snapshot must not be mistaken for a crash leftover.
    m = Mac("grace_seconds=1"); m.env["LIDAGENT_TEST_SLOWLAUNCH"] = "1"; m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); time.sleep(1.5)
    ok("guard survives a slow launch", m.pm() == GUARD and "active" in m.ask("status"), m.pm()); os.kill(m.pid(), signal.SIGKILL); time.sleep(.2)
    m.cli("start", "--id", "b"); time.sleep(1.5); ok("also right after a crash", m.pm() == GUARD, m.pm()); m.cli("restore"); ok("true originals restored", m.pm() == m.orig, m.pm())

def t_refused():
    m = Mac("grace_seconds=1"); m.write("deny", "disablesleep"); m.cli("start", "--id", "a"); time.sleep(.5)
    ok("refused disablesleep deletes the snapshot", m.read("s/snapshot.kv") is None and m.pm() == m.orig, m.read("s/snapshot.kv")); ok("Admin needed shown", "Admin needed" in m.ask("energy"))
    m.cli("done", "--id", "a"); time.sleep(.6); ok("warning is never hidden", m.ui()["hidden"] == "false"); wait(lambda: not m.pid())
    m.cli("start", "--id", "a"); time.sleep(.4); m.ask("toggle"); ok("click asks for admin and applies", wait(lambda: m.pm()["SleepDisabled"] == 1), m.pm()); m.write("deny", ""); m.cli("restore"); ok("restored", m.pm() == m.orig, m.pm())
    m.write("deny", "disablesleep admin"); m.cli("start", "--id", "a"); time.sleep(.4); m.ask("toggle"); ok("Admin cancelled shown", wait(lambda: "Admin cancelled" in m.ask("energy"))); ok("nothing left behind", m.pm()["SleepDisabled"] == 0 and m.read("s/snapshot.kv") is None)
    m.write("deny", ""); m.cli("restore")

def t_animation():
    m = Mac("grace_seconds=4"); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); time.sleep(.3); m.cli("done", "--id", "a"); peak = 0; low = 9; op = 1; t = time.time(); end = 0
    while time.time() - t < .8:
        u = m.ui()
        if u.get("animating") == "true": peak = max(peak, float(u["scale"])); low = min(low, float(u["scale"])); op = min(op, float(u["opacity"]))
        elif u.get("hidden") == "true": end = end or time.time() - t
    ok(f"pop to {peak:.2f}, shrink to {low:.2f}, opacity {op:.2f}, gone at {end*1000:.0f} ms", 1.05 < peak < 1.13 and low < .9 and op < .4 and end < .6, m.ui())
    m.cli("start", "--id", "b"); u = m.ui(); ok("returns during grace", u["hidden"] == "false" and u["visible"] == "true" and u["alpha"] == "1.0"); time.sleep(.3)
    m.cli("done", "--id", "b"); m.cli("start", "--id", "c"); time.sleep(.5); u = m.ui(); ok("start mid-fade cancels it", u["hidden"] == "false" and u["animating"] == "false" and u["scale"] == "1.0", u)
    m.ask("menu"); wait(lambda: m.ui()["menuOpen"] == "true", 1); opened = m.ui()["menuOpen"]; m.cli("done", "--id", "c"); time.sleep(.5); u = m.ui()
    ok("fade waits for the open menu", opened == "true" and u["hidden"] == "false" and u["animating"] == "false", (opened, u)); ok("then fades", wait(lambda: m.ui()["hidden"] == "true", 3), m.ui())
    m.cli("start", "--id", "d"); time.sleep(.2); m.ask("stop"); ok("Stop & Quit", wait(lambda: not m.pid(), 2) and m.pm() == m.orig)

def t_switches():
    # Someone using the Mac meanwhile moves the selection or closes the menu, so each step first gets the menu into place.
    m = Mac("grace_seconds=1"); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD)
    def opened():
        if m.ui()["menuOpen"] != "true": m.ask("menu-long"); wait(lambda: m.ui()["menuOpen"] == "true", 2); time.sleep(.3)
        return m.ui()["menuOpen"] == "true"
    def flips(key, event, row=None):
        for _ in range(5):
            if not opened(): continue
            for _ in range(6):
                if row is None or m.ui()["selected"] == row: break
                m.ask("ev:down"); time.sleep(.12)
            else: continue
            before = m.ui()[key]; m.ask("ev:" + event)
            if wait(lambda: m.ui()[key] != before, 1): return m.ui()["menuOpen"] == "true"
            print("info  disturbed, trying again")
        return False
    ok("menu opens with both switches on", opened() and m.ui()["effSwitch"] == m.ui()["chimeSwitch"] == "true", m.ui())
    ok("click on the row flips Efficiency Mode, menu stays open", flips("effSwitch", "click-eff"), m.ui()); ok("setting follows the switch", wait(lambda: m.pm()["lowpowermode"] == 0) and "efficiency_mode=0" in m.read("s/config.kv"))
    ok("click flips Permission Chime", flips("chimeSwitch", "click-chime") and "permission_chime=0" in m.read("s/config.kv"), m.ui())
    for key, row in (("effSwitch", "E"), ("chimeSwitch", "P")):
        for k in ("space", "return"): ok(f"{k} flips {key}, menu stays open", flips(key, k, row), m.ui())
    m.cli("restore"); ok("restored", m.pm() == m.orig)

def t_reduce():
    m = Mac("grace_seconds=3"); m.env["LIDAGENT_TEST_REDUCE"] = "1"; m.cli("start", "--id", "a"); time.sleep(.4); m.cli("done", "--id", "a"); scales = set(); t = time.time(); end = 0
    while time.time() - t < .5:
        u = m.ui()
        if u.get("animating") == "true": scales.add(u["scale"])
        elif u.get("hidden") == "true": end = end or time.time() - t
    ok(f"Reduce Motion: fade only, {end*1000:.0f} ms", scales <= {"1.0"} and 0 < end < .35, scales); m.cli("restore")

def t_expiry():
    m = Mac("grace_seconds=0", scale="0.0002"); m.cli("start", "--id", "a"); time.sleep(.8); ok("process-less session still active early", "session:" in m.ask("status")); ok("expires after 180 min (scaled)", wait(lambda: not m.pid(), 4) and m.pm() == m.orig)

def t_input():
    m = Mac("grace_seconds=0")
    for bad in ["", "{", "[]", '{"session_id":5}', "x" * 200000]:
        r = m.cli("start", "--from-hook", "UserPromptSubmit", "--agent", HOST, stdin=bad); ok(f"malformed hook input ({len(bad)} bytes)", r.returncode == 0 and not r.stdout + r.stderr, r)
    ok("starts nothing", not m.pid()); t = time.time(); r = m.cli("done", "--from-hook", "Stop", stdin='{"session_id":"q"}'); ok("done without an app starts nothing", r.returncode == 0 and time.time() - t < .5 and not m.pid())

def t_uninstall():
    m = Mac("grace_seconds=0"); os.makedirs(m.h + "/." + HOST); other = dict(type="command", command="echo mine"); ours = dict(type="command", command='"/Applications/Lid Agent.app/Contents/MacOS/lidagent" done --from-hook Stop')
    m.write(f".{HOST}/settings.json", json.dumps(dict(model="x", hooks=dict(Stop=[dict(hooks=[other, ours])], SessionEnd=[dict(hooks=[ours])], PreToolUse=[dict(matcher="Bash", hooks=[other])]))))
    os.chmod(m.h + f"/.{HOST}/settings.json", 0o644)
    r = m.cli("uninstall"); ok("settings.json keeps its permissions", oct(os.stat(m.h + f"/.{HOST}/settings.json").st_mode)[-3:] == "644"); j = json.loads(m.read(f".{HOST}/settings.json"))
    ok("uninstall removes only our hooks", j == dict(model="x", hooks=dict(Stop=[dict(hooks=[other])], PreToolUse=[dict(matcher="Bash", hooks=[other])])), j); ok("backup made, data folder removed", any(".bak" in f for f in os.listdir(m.h + "/." + HOST)) and not os.path.exists(m.h + "/s"), r)

def t_windows():
    for env, name in (("", "location"), ("LIDAGENT_TEST_INSTALLED", "setup")):
        m = Mac("grace_seconds=1"); m.write("s/config.kv", ""); m.env[env or "X"] = "1"; m.cli("setup")
        ok(f"{name} window opens", wait(lambda: m.ask("ping")) and wait(lambda: m.ask("shot") and m.read_size("window.png") > 1000, 4)); ok("nothing changed by opening it", m.pm() == m.orig and not os.path.exists(m.h + "/bin"))
        if os.environ.get("KEEP"): shutil.copy(m.h + "/window.png", f"{os.environ['KEEP']}/{name}.png")
        os.kill(m.pid(), signal.SIGTERM)

def t_footprint():
    m = Mac(); m.cli("start", "--id", "a"); time.sleep(6); p = str(m.pid())
    cpu = lambda: sum(float(x) * 60 ** i for i, x in enumerate(reversed(sh("ps", "-o", "cputime=", "-p", p).stdout.strip().split(":"))))
    c = cpu(); time.sleep(8); d = cpu() - c
    foot = re.search(r"phys_footprint: (.*)", sh("footprint", p).stdout); rss = int(sh("ps", "-o", "rss=", "-p", p).stdout) / 1024
    th = len(sh("ps", "-M", p).stdout.strip().splitlines()) - 1; print(f"info  RSS {rss:.0f} MB, footprint {foot and foot[1]}, threads {th}, CPU {d:.2f}s in 8s"); names = sh("sample", p, "1", "-mayDie").stdout; ok("idle CPU ~0", d <= .02); ok("no socket or worker threads of ours", th <= 7 and "CFSocket" not in names); m.cli("restore")

if __name__ == "__main__":
    if sh("pgrep", "-f", "/Applications/Lid Agent.app/Contents/MacOS/lidagent").stdout: sys.exit("Run `lidagent restore` first: the installed app clamps the agent running these tests, which skews them.")
    build(); only = sys.argv[1:]; todo = {}
    try:
        for n, f in list(globals().items()):
            if n.startswith("t_") and (not only or n[2:] in only): todo[n[2:]] = f
        def go(n): threading.current_thread().name = n; todo[n]()
        solo = [n for n in ("switches", "animation", "reduce", "footprint") if n in todo]  # these measure time
        with ThreadPoolExecutor(5) as ex: list(ex.map(go, [n for n in todo if n not in solo]))
        for n in solo: go(n)
    finally:
        for p in procs: p.kill()
        for x in sh("pgrep", "-f", BIN).stdout.split(): os.kill(int(x), signal.SIGTERM)
        time.sleep(.5); shutil.rmtree(T, ignore_errors=True)
    print(f"\n{len(fails)} failed" + (": " + "; ".join(fails) if fails else "")); sys.exit(bool(fails))
