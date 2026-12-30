#!/usr/bin/env python3
"""Behaviour tests against a -D TESTING build and a stand-in pmset. Changes no system setting.
A few icons appear in the menu bar and one chime plays while it runs.
TEST_ARCH=x86_64 runs the Intel build through Rosetta, TEST_FLAGS adds compiler flags such as -sanitize=address."""
import json, os, re, shutil, signal, socket, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = os.path.realpath(tempfile.mkdtemp())
APP = T + "/Lid Agent.app"; BIN = APP + "/Contents/MacOS/lidagent"
ORIG = dict(SleepDisabled=0, lowpowermode=1, powernap=1)
HOST = re.search(r'name = "(\w+)"', open(ROOT + "/Sources/HostAgent.swift").read())[1].lower()  # the agent whose hooks are installed
SLOW = 4 if "TEST_ARCH" in os.environ or "TEST_FLAGS" in os.environ else 1  # translated or instrumented builds take longer
fails, procs = [], []

def sh(*a, **k): return subprocess.run(a, capture_output=True, text=True, **k)

def build():
    os.makedirs(APP + "/Contents/MacOS"); os.makedirs(APP + "/Contents/Resources")
    sdk = sh("xcrun", "--sdk", "macosx", "--show-sdk-path").stdout.strip()
    src = [f"{ROOT}/Sources/{f}" for f in os.listdir(ROOT + "/Sources")]
    subprocess.run(["swiftc", "-D", "TESTING", "-target", os.environ.get("TEST_ARCH", "arm64") + "-apple-macos12.0", "-sdk", sdk, "-default-isolation", "MainActor",
                    "-Osize", "-whole-module-optimization", "-runtime-compatibility-version", "none", "-warnings-as-errors",
                    *os.environ.get("TEST_FLAGS", "").split(), *src, "-o", BIN], check=True)
    for f in os.listdir(ROOT + "/build/resources"): shutil.copy(f"{ROOT}/build/resources/{f}", APP + "/Contents/Resources")
    plist = open(ROOT + "/Tools/Info.plist").read().replace("local.lidagent.app", "local.lidagent.test")
    open(APP + "/Contents/Info.plist", "w").write(plist)
    subprocess.run(["codesign", "--force", "--sign", "-", APP], check=True, capture_output=True)
    t = time.time(); sh(BIN, "help", env=dict(os.environ, LIDAGENT_TEST_HOME=T)); print(f"info  first launch {time.time() - t:.1f}s")  # Rosetta translates it here
    # A program named like the host agent that runs a shell command, for the process lookup.
    open(T + "/c.c", "w").write("#include <stdlib.h>\nint main(int c,char**v){return system(v[1])>>8;}")
    subprocess.run(["cc", T + "/c.c", "-o", T + "/" + HOST], check=True)
    open(T + "/pmset", "w").write(f"""#!/usr/bin/env python3
import json, os, sys, time
H = os.environ["LIDAGENT_TEST_HOME"]; a = sys.argv[1:]; s = json.load(open(H + "/pm"))
if a[0] == "-g" and os.path.exists(H + "/unreadable"): sys.exit(1)
if a == ["-g"]: print("System-wide power settings:\\n %s\\t\\t%d" % ("Renamed" if os.path.exists(H + "/renamed") else "SleepDisabled", s["SleepDisabled"]))
elif a == ["-g", "custom"]:
    print("Battery Power:"); [print(" %s  %d" % (k, v)) for k, v in s.items() if k != "SleepDisabled"]
    print("AC Power:\\n lowpowermode 0\\n powernap 1")
else:
    k = a[1]; deny = open(H + "/deny").read().split() if os.path.exists(H + "/deny") else []
    if os.environ.get("ADMIN") and os.path.exists(H + "/landing"): open(H + "/landed", "w"); time.sleep(.15); s = json.load(open(H + "/pm"))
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
    def kill(s, sig):
        p = s.pid(); p > 0 and os.kill(p, sig)  # 0 would mean our own process group
    def write(s, f, t):
        os.makedirs(os.path.dirname(f"{s.h}/{f}"), exist_ok=True)
        open(f"{s.h}/{f}", "w").write(t)
    def read(s, f): return open(f"{s.h}/{f}").read() if os.path.exists(f"{s.h}/{f}") else None
    def battery(s, ac=0, pct=80, thermal=0): s.write("battery", f"ac={ac}\npct={pct}\nmah=3500\nthermal={thermal}\n")
    def cli(s, *a, stdin=None): return sh(BIN, *a, env=s.env, input=stdin if stdin is not None else "")
    def hook(s, verb, event, sid="S", **extra):
        return s.cli(verb, "--from-hook", event, "--agent", HOST, stdin=json.dumps(dict(session_id=sid, **extra))) if verb == "start" \
            else s.cli(verb, "--from-hook", event, stdin=json.dumps(dict(session_id=sid, **extra)))
    def ask(s, cmd):
        c = socket.socket(socket.AF_UNIX); c.settimeout(3)
        try:
            c.connect(s.h + "/s/ctl.sock"); c.sendall(json.dumps({"cmd": cmd}).encode())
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
    end = time.time() + secs * SLOW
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
    ok("no idle sleep", re.search(rf"pid {m.pid()}\(.*PreventUserIdleSystemSleep", a), a)
    ok("green light while working", m.ui()["light"] == "green", m.ui()); m.ask("shot"); os.environ.get("KEEP") and shutil.copy(m.h + "/bar.png", os.environ["KEEP"])
    u = m.ui(); ok("template icon, 36x18, alpha 1", u["image"] == "menu-main" and u["template"] == "true" and "36.0, 18.0" in u["size"] and u["alpha"] == "1.0", u)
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
        m.cli("start", "--label", l, "--id", str(i)); ok(f"menu names {l}", shown in m.ask("energy").split("|")[1], m.ask("energy")); ok(f"icon shows {l}", m.ui()["image"] == "menu-" + {HOST: "main", "codex": "chatgpt"}.get(l, l), m.ui())
    m.cli("start", "--id", "9"); ok("other tools get the plain badge", m.ui()["image"] == "menu-generic", m.ui()); m.cli("done", "--id", "9")
    m.cli("done", "--id", "3"); m.cli("done", "--id", "1"); m.cli("done", "--id", "2"); ok("only the remaining agent is named", f"· {HOST.title()} active" in m.ask("energy") and m.ui()["image"] == "menu-main", m.ask("energy"))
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
    m = Mac("grace_seconds=3"); m.cli("start", "--id", "a"); ask = dict(hook_event_name="PermissionRequest", tool_name="Bash", permission_mode="default")
    for what, p in (("idle", dict(hook_event_name="Notification", notification_type="idle_prompt")), ("late reminder", dict(hook_event_name="Notification", notification_type="permission_prompt")), ("question", dict(ask, tool_name="AskUserQuestion")), ("plan", dict(ask, tool_name="ExitPlanMode")),
                    ("question about to be asked", dict(ask, hook_event_name="PreToolUse", tool_name="AskUserQuestion")), ("form", dict(hook_event_name="Elicitation")), ("refused without asking", dict(ask, permission_mode="dontAsk")), ("tool call", dict(ask, hook_event_name="PreToolUse")), ("finished", dict(hook_event_name="Stop")), ("empty", {})):
        m.cli("chime", "--from-hook", stdin=json.dumps(p)); ok(f"no chime: {what}", m.ui()["sound"] == "false" and "last chime" not in m.ask("status"))
    m.cli("chime", "--from-hook", stdin=json.dumps(ask)); ok("permission request chimes at once", m.ui()["sound"] == "true" and "last chime: " in m.ask("status")); m.cli("restore")

def t_recovery():
    m = Mac("grace_seconds=1"); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); c = m.read("s/config.kv"); m.kill(signal.SIGKILL); time.sleep(.2)
    ok("crash leaves the snapshot", m.read("s/snapshot.kv") and m.pm() == GUARD); m.cli("start", "--id", "b"); wait(lambda: m.pm() == GUARD); m.cli("done", "--id", "b")
    ok("next run restores the true originals", wait(lambda: not m.pid()) and m.pm() == m.orig and m.read("s/config.kv") == c, m.pm())
    m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.kill(signal.SIGKILL); time.sleep(.2); r = m.cli("restore"); ok("CLI restore after a crash", r.returncode == 0 and m.pm() == m.orig, r)
    m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.kill(signal.SIGTERM); ok("SIGTERM restores", wait(lambda: not m.pid()) and m.pm() == m.orig)
    m = Mac("grace_seconds=1", orig=dict(ORIG, lowpowermode=0)); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.cli("restore"); ok("Low Power Mode off stays off", m.pm() == m.orig, m.pm())
    m = Mac("grace_seconds=1", orig=dict(SleepDisabled=0, powermode=2, powernap=1)); m.cli("start", "--id", "a"); wait(lambda: m.pm().get("powermode") == 1); m.cli("restore"); ok("High Power 2 comes back", m.pm() == m.orig, m.pm())

def t_normal():
    # However the work ends, nothing of ours may stay behind.
    held = lambda p: f"pid {p}(" in sh("pmset", "-g", "assertions").stdout
    for how in ("done", "agent killed", "restore", "low battery", "app stopped"):
        m = Mac("grace_seconds=1"); a = sleeper(); time.sleep(.1); n0 = nice(a.pid); m.cli("start", "--id", "a", "--pid", str(a.pid)); up = wait(lambda: m.pm() == GUARD and held(m.pid()) and nice(a.pid) != n0); app = m.pid()
        if how == "done": m.cli("done", "--id", "a")
        elif how == "agent killed": a.kill(); a.wait()
        elif how == "restore": m.cli("restore")
        elif how == "low battery": m.battery(pct=15); m.ask("poke")
        else: m.kill(signal.SIGTERM)
        ok(f"back to normal after: {how}", up and wait(lambda: not m.pid(), 8) and m.pm() == m.orig and m.read("s/snapshot.kv") is None and not held(app) and (how == "agent killed" or nice(a.pid) == n0), (up, m.pid(), m.pm(), nice(a.pid), n0))
    m = Mac("grace_seconds=1"); go = T + "/go"; c = subprocess.Popen([T + "/" + HOST, f"echo '{{\"session_id\":\"Z\"}}' | '{BIN}' start --from-hook UserPromptSubmit --agent {HOST} --auto-pid; while [ ! -e {go} ]; do sleep .05; done; echo '{{\"session_id\":\"Z\"}}' | '{BIN}' done --from-hook Stop; sleep 30"], env=m.env, start_new_session=True); procs.append(c); n0 = nice(os.getpid())
    slow = wait(lambda: m.pm() == GUARD and nice(c.pid) != n0); m.kill(signal.SIGKILL); time.sleep(.2); open(go, "w").close(); ok("back to normal when the app was killed first", slow and wait(lambda: m.pm() == m.orig) and wait(lambda: nice(c.pid) == n0), (slow, m.pm(), nice(c.pid), n0)); os.killpg(c.pid, signal.SIGKILL); c.wait()
    m = Mac("grace_seconds=1"); m.write("deny", "disablesleep"); m.cli("start", "--id", "a"); time.sleep(.5); m.ask("toggle"); up = wait(lambda: m.pm()["SleepDisabled"] == 1); m.cli("done", "--id", "a"); ok("asks for the password again to turn sleep back on", up and wait(lambda: not m.pid(), 8) and m.pm() == m.orig, (up, m.pm()))
    m = Mac("grace_seconds=1"); m.write("deny", "disablesleep"); m.cli("start", "--id", "a"); time.sleep(.5); m.ask("toggle"); up = wait(lambda: m.pm()["SleepDisabled"] == 1); m.write("deny", "disablesleep admin"); m.cli("done", "--id", "a")
    ok("password refused: stays open with an orange light", up and wait(lambda: m.ui()["light"] == "orange" and m.ui()["hidden"] == "false", 8) and "Admin" in m.ask("energy"), m.ask("energy")); m.write("deny", ""); m.ask("stop"); ok("and quitting tries again", wait(lambda: not m.pid(), 8) and m.pm() == m.orig, m.pm())

def t_early():
    # The session arrives before AppKit finishes launching; its snapshot must not be mistaken for a crash leftover.
    m = Mac("grace_seconds=1"); m.env["LIDAGENT_TEST_SLOWLAUNCH"] = "1"; m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); time.sleep(1.5)
    ok("guard survives a slow launch", m.pm() == GUARD and "active" in m.ask("status"), m.pm()); m.kill(signal.SIGKILL); time.sleep(.2)
    m.cli("start", "--id", "b"); time.sleep(1.5 if SLOW == 1 else 3); ok("also right after a crash", m.pm() == GUARD, m.pm()); m.cli("restore"); ok("true originals restored", m.pm() == m.orig, m.pm())

def t_refused():
    m = Mac("grace_seconds=1"); m.write("deny", "disablesleep"); m.cli("start", "--id", "a"); time.sleep(.5)
    ok("refused disablesleep deletes the snapshot", wait(lambda: m.read("s/snapshot.kv") is None) and m.pm() == m.orig, m.read("s/snapshot.kv")); ok("Admin needed shown", "Admin needed" in m.ask("energy") and m.ui()["light"] == "orange", m.ui())
    m.cli("done", "--id", "a"); time.sleep(.6); ok("warning is never hidden", m.ui()["hidden"] == "false"); wait(lambda: not m.pid())
    m.cli("start", "--id", "a"); time.sleep(.4); m.ask("toggle"); ok("click asks for admin and applies", wait(lambda: m.pm()["SleepDisabled"] == 1), m.pm()); m.write("deny", ""); m.cli("restore"); ok("restored", m.pm() == m.orig, m.pm())
    m.write("deny", "disablesleep admin"); m.cli("start", "--id", "a"); time.sleep(.4); m.ask("toggle"); ok("Admin cancelled shown", wait(lambda: "Admin cancelled" in m.ask("energy"))); ok("nothing left behind", m.pm()["SleepDisabled"] == 0 and m.read("s/snapshot.kv") is None)
    m.write("deny", ""); m.cli("restore")

def t_dialog():
    # An administrator dialog is on screen while something else happens.
    def asking(cfg="grace_seconds=1"):
        m = Mac(cfg); m.write("deny", "disablesleep"); m.write("dialog", ""); m.cli("start", "--id", "a"); time.sleep(.5); m.ask("toggle"); time.sleep(.8); return m
    m = asking("grace_seconds=9"); m.battery(pct=15); m.ask("poke"); ok("low battery quits even with the dialog open", wait(lambda: not m.pid(), 3) and m.pm() == m.orig, m.ask("energy")); m.cli("restore"); os.unlink(m.h + "/dialog")
    m = asking("grace_seconds=9"); m.cli("done", "--id", "a"); m.ask("reopen"); time.sleep(.5); os.path.exists(m.h + "/dialog") and os.unlink(m.h + "/dialog"); time.sleep(.8)
    ok("a dialog left over from a finished agent changes nothing", wait(lambda: m.pm() == m.orig), (m.pm(), m.read("s/snapshot.kv"))); m.cli("restore")
    m = asking("grace_seconds=9"); m.write("landing", ""); os.unlink(m.h + "/dialog"); landing = wait(lambda: os.path.exists(m.h + "/landed")); m.cli("restore"); time.sleep(1)
    ok("approved as the agent finishes: sleep still comes back", landing and m.pm() == m.orig and m.read("s/snapshot.kv") is None, (landing, m.pm()))
    m = Mac("grace_seconds=1"); m.write("deny", "disablesleep"); m.write("unreadable", ""); m.cli("start", "--id", "a"); time.sleep(.5); m.ask("toggle"); time.sleep(1); os.unlink(m.h + "/unreadable")
    ok("no change when the originals could not be read", m.pm() == m.orig, m.pm()); m.cli("restore")

def t_osupdate():
    m = Mac("grace_seconds=1"); m.write("os", "build=A1"); m.write("sudoers", ""); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.cli("done", "--id", "a"); wait(lambda: not m.pid())
    ok("remembers the macOS build the rule worked on", "rule_build=A1" in m.read("s/config.kv"), m.read("s/config.kv"))
    os.unlink(m.h + "/sudoers"); m.write("deny", "disablesleep"); m.write("os", "build=B2"); m.cli("start", "--id", "a")
    ok("rule lost in an update: asks by itself and guards", wait(lambda: m.pm()["SleepDisabled"] == 1), m.pm()); m.write("deny", ""); m.cli("restore"); wait(lambda: not m.pid())
    m.write("os", "build=C3"); m.write("deny", "disablesleep admin"); m.cli("start", "--id", "a"); ok("declined: says so", wait(lambda: "Admin cancelled" in m.ask("energy"))); m.cli("restore"); wait(lambda: not m.pid())
    m.write("deny", "disablesleep"); m.cli("start", "--id", "a"); time.sleep(1); ok("and is not asked again", m.pm()["SleepDisabled"] == 0 and "Admin needed" in m.ask("energy"), m.ask("energy")); m.write("deny", ""); m.cli("restore")
    m = Mac("grace_seconds=1"); m.write("renamed", ""); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.cli("done", "--id", "a"); ok("sleep comes back when pmset renames its line", wait(lambda: not m.pid()) and m.pm() == m.orig, m.pm())

def t_grace():
    m = Mac("grace_seconds=1"); m.cli("run", "--grace", "60", "--", "sleep", "1"); ok("run --grace holds on", not wait(lambda: not m.pid(), 2 / SLOW)); m.cli("start", "--id", "a"); m.cli("done", "--id", "a"); ok("but not for the next agent", wait(lambda: not m.pid(), 5) and m.pm() == m.orig, m.ask("status")); m.cli("restore")
    m = Mac("grace_seconds=1"); m.write("s/config.kv", "grace_seconds=1\n"); m.env["LIDAGENT_TEST_INSTALLED"] = "1"; m.cli("setup"); wait(lambda: m.ask("ping")); app = m.pid(); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.cli("done", "--id", "a")
    ok("setup window stays open when an agent finishes, sleep settings go back", wait(lambda: m.pm() == m.orig) and not wait(lambda: m.pid() != app, 2 / SLOW) and "[" in m.ask("message"), (m.pid(), app, m.pm())); m.cli("restore")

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
        m.kill(signal.SIGTERM)

def installed(m):
    """Puts a copy of the app where the hooks expect it, so they can be run for real."""
    shutil.copytree(APP, m.h + "/Applications/Lid Agent.app"); m.env["LIDAGENT_TEST_INSTALLED"] = "1"; return m

def fire(m, file, event, payload, name=None):
    """Runs the installed hook commands for an event the way the agent does, and returns what they printed."""
    j = json.loads(m.read(file)); hooks = j[name][event] if name else [h for g in j["hooks"][event] for h in g["hooks"]]
    rs = [sh("sh", "-c", h["command"], env=m.env, input=json.dumps(payload)) for h in hooks]
    return "".join(r.stdout + r.stderr + ("" if r.returncode == 0 else f"exit {r.returncode}") for r in rs)

CODEX, GEMINI, ANTI = ".codex/hooks.json", ".gemini/settings.json", ".gemini/config/hooks.json"

def t_vendors():
    m = installed(Mac("grace_seconds=1", scale="0.05")); os.makedirs(m.h + "/.codex"); os.makedirs(m.h + "/.gemini/config"); mine = {"ui": {"theme": "x"}, "hooks": {"disabled": ["a"], "AfterAgent": [{"hooks": [{"type": "command", "command": "true"}]}]}}
    m.write(GEMINI, json.dumps(mine)); m.cli("start", "--id", "a"); ok("hooks appear in all three", wait(lambda: all("lidagent" in (m.read(f) or "") for f in (CODEX, GEMINI, ANTI))))
    m.cli("restore"); before = {f: m.read(f) for f in (CODEX, GEMINI, ANTI)}; m.cli("start", "--id", "a"); time.sleep(.8); ok("second launch changes nothing", all(m.read(f) == t for f, t in before.items())); m.cli("restore")
    m.write("s/config.kv", "setup_done=1\ngrace_seconds=2\nhosts=codex,gemini,antigravity\n"); m.env["LIDAGENT_TEST_TIMESCALE"] = "1"
    base = dict(session_id="c1", transcript_path=None, cwd="/", model="x", permission_mode="default")
    out = fire(m, CODEX, "UserPromptSubmit", dict(base, hook_event_name="UserPromptSubmit", turn_id="t", prompt="hi")); ok("Codex prompt starts it, silently", "s:c1 " in m.ask("status") and "agent=ChatGPT" in m.ask("status") and out == "", (out, m.ask("status")))
    fire(m, CODEX, "SubagentStart", dict(base, agent_id="w", agent_type="x")); fire(m, CODEX, "Stop", dict(base, stop_hook_active=False, last_assistant_message="ok")); s = m.ask("status"); ok("Codex subagent outlives the turn", "s:c1:w" in s and "s:c1 " not in s, s)
    fire(m, CODEX, "SubagentStop", dict(base, agent_id="w")); ok("Codex ends", "session:" not in m.ask("status")); fire(m, CODEX, "UserPromptSubmit", base); fire(m, CODEX, "SubagentStart", dict(base, agent_id="w")); fire(m, CODEX, "Interrupt", base); ok("Codex interrupt ends everything", "session:" not in m.ask("status"), m.ask("status"))
    fire(m, CODEX, "PermissionRequest", dict(base, tool_name="Bash", hook_event_name="PermissionRequest")); ok("Codex approval chimes", m.ui()["sound"] == "true")
    g = dict(session_id="g1", transcript_path="/x", cwd="/", timestamp="now"); out = fire(m, GEMINI, "BeforeAgent", dict(g, prompt="p" * 300000)); s = m.ask("status"); ok("Gemini CLI prompt starts it, silently", "s:g1 " in s and "agent=Gemini" in s and out == "", (out, s))
    out = fire(m, GEMINI, "AfterAgent", dict(g, prompt="p", prompt_response="r" * 2000000, stop_hook_active=False)); ok("Gemini CLI long answer ends it", "session:" not in m.ask("status") and out == "", out)
    fire(m, GEMINI, "Notification", dict(g, notification_type="ToolPermission", message="m")); t = json.loads(m.read(GEMINI)); ok("Gemini CLI timeouts are milliseconds", t["hooks"]["BeforeAgent"][0]["hooks"][0]["timeout"] == 10000 and t["ui"] == mine["ui"])
    a = dict(conversationId="r", rootConversationId="r", hookEventName="PreInvocation"); ag = lambda e, **k: fire(m, ANTI, e, dict(a, **k), "lid-agent")
    out = ag("PreInvocation", invocationNum=0); ok("Antigravity starts it and gets JSON", json.loads(out) == {} and "s:r " in m.ask("status") and "agent=Gemini" in m.ask("status"), out)
    ag("PreInvocation", invocationNum=1); ag("PreInvocation", conversationId="sub"); s = m.ask("status"); ok("one session per conversation", s.count("session:") == 2 and "s:r:sub" in s, s)
    ag("Stop", fullyIdle=False, terminationReason="NO_TOOL_CALL"); ok("a background command keeps it awake", "s:r " in m.ask("status")); ag("Stop", conversationId="sub", fullyIdle=True); out = ag("Stop", fullyIdle=True); ok("Antigravity ends", "session:" not in m.ask("status") and json.loads(out) == {}, m.ask("status"))
    ok("quits and restores", wait(lambda: not m.pid()) and m.pm() == m.orig); shutil.rmtree(m.h + "/Applications"); ok("hooks stay quiet once the app is in the Trash", fire(m, CODEX, "UserPromptSubmit", base) + ag("Stop") == "")
    r = m.cli("uninstall"); ok("uninstall puts every file back", json.loads(m.read(GEMINI)) == mine and m.read(CODEX) is None and m.read(ANTI) is None and not os.path.exists(m.h + "/.codex"), r)

def t_adopt():
    m = installed(Mac("grace_seconds=1", scale="0.03")); go = lambda: (m.cli("start", "--id", "a"), wait(lambda: m.ask("ui")), time.sleep(.7 if SLOW == 1 else 2), m.cli("restore"))
    go(); ok("no agent, no files", not os.path.exists(m.h + "/.codex") and not os.path.exists(m.h + "/.gemini")); os.makedirs(m.h + "/Applications/ChatGPT.app"); os.makedirs(m.h + "/Applications/Gemini.app"); go()
    ok("found by their apps later", "lidagent" in (m.read(CODEX) or "") and "lidagent" in (m.read(ANTI) or "") and m.read(GEMINI) is None); m.write(CODEX, "{}"); go(); ok("hooks removed by hand stay removed", m.read(CODEX) == "{}")
    j = json.loads(m.read(ANTI)); j["lid-agent"]["enabled"] = False; j["lid-agent"]["Stop"] = []; j["mine"] = {"Stop": []}; m.write(ANTI, json.dumps(j)); go(); j = json.loads(m.read(ANTI)); ok("old hooks refreshed, off switch kept", j["lid-agent"]["enabled"] is False and j["lid-agent"]["Stop"] and j["mine"] == {"Stop": []}, j)
    for name, text in dict(comments='{ // mine\n "a": 1 }', broken="{", array="[1]", hooks_text='{"hooks": "x"}', event_text='{"hooks": {"BeforeAgent": "x"}}', binary="\x00\x01").items():
        m.write(GEMINI, text); m.write("s/config.kv", "setup_done=1\ngrace_seconds=1\n"); go(); r = m.cli("uninstall"); ok(f"unusual settings left alone: {name}", m.read(GEMINI) == text and r.returncode == 0, m.read(GEMINI))
    m.write(GEMINI, " \n"); m.write("s/config.kv", "setup_done=1\n"); go(); ok("empty settings file is filled", "lidagent" in m.read(GEMINI)); m.cli("uninstall")
    os.makedirs(m.h + "/dot"); m.write("dot/g.json", '{"n": 9007199254740993, "f": 0.1, "u": "é😀/", "z": null}'); os.path.exists(m.h + "/" + GEMINI) and os.unlink(m.h + "/" + GEMINI); os.symlink(m.h + "/dot/g.json", m.h + "/" + GEMINI); os.chmod(m.h + "/dot/g.json", 0o640); m.cli("status"); m.write("s/config.kv", "setup_done=1\n"); go(); j = json.loads(m.read(GEMINI))
    ok("symlink, mode and odd values survive", os.path.islink(m.h + "/" + GEMINI) and oct(os.stat(m.h + "/dot/g.json").st_mode)[-3:] == "640" and (j["n"], j["f"], j["u"], j["z"]) == (9007199254740993, .1, "é😀/", None) and "hooks" in j, j)
    m.cli("uninstall"); ok("still a symlink after uninstall", os.path.islink(m.h + "/" + GEMINI) and "hooks" not in json.loads(m.read(GEMINI)))
    m = installed(Mac("grace_seconds=1", scale="0.03")); os.makedirs(m.h + "/.codex"); m.write(CODEX, "{}"); os.chmod(m.h + "/.codex", 0o500); m.cli("start", "--id", "a"); time.sleep(.7); ok("read-only folder: no crash, file intact", m.read(CODEX) == "{}" and m.pid()); os.chmod(m.h + "/.codex", 0o700); m.cli("restore")

def t_lock():
    m = Mac("grace_seconds=1"); m.write("locked", "locked=0\n"); m.cli("start", "--id", "a"); p = m.pid()
    def lit(): return bool(re.search(rf"pid {p}\(.*PreventUserIdleDisplaySleep", sh("pmset", "-g", "assertions").stdout))
    def awake(): return bool(re.search(rf"pid {p}\(.*PreventUserIdleSystemSleep", sh("pmset", "-g", "assertions").stdout))
    ok("no automatic lock while working", wait(lit)); m.write("locked", "locked=1\n"); m.ask("lock-changed"); ok("locked by the user: display may sleep, the Mac may not", wait(lambda: not lit()) and awake() and m.pm() == GUARD)
    m.write("locked", "locked=0\n"); m.ask("lock-changed"); ok("held again after unlocking", wait(lit)); m.cli("restore"); ok("lets go of both at the end", wait(lambda: not lit() and not awake()))
    m.write("locked", "locked=1\n"); m.cli("start", "--id", "b"); p = m.pid(); ok("started while locked: display may sleep", wait(awake) and not lit()); m.cli("restore")

def t_requests():
    m = installed(Mac("grace_seconds=2\nhosts=" + HOST)); f = f".{HOST}/settings.json"
    old = dict(type="command", command='test ! -x "/Applications/Lid Agent.app/Contents/MacOS/lidagent" || "/Applications/Lid Agent.app/Contents/MacOS/lidagent" chime --from-hook'); mine = dict(matcher="Bash", hooks=[dict(type="command", command="true")])
    m.write(f, json.dumps(dict(hooks=dict(PreToolUse=[mine, dict(matcher="AskUserQuestion|ExitPlanMode", hooks=[old])], Notification=[dict(matcher="permission_prompt|elicitation_dialog", hooks=[old])], PermissionRequest=[dict(hooks=[old])])))); m.cli("start", "--id", "a")
    ok("an update removes the older chime hooks", wait(lambda: "AskUserQuestion" not in m.read(f), 8), m.read(f)); h = json.loads(m.read(f))["hooks"]
    ok("only permission requests are hooked, the user's own hook kept", [e for e in h if "chime" in json.dumps(h[e])] == ["PermissionRequest"] and h["PreToolUse"] == [mine] and len(h["PermissionRequest"]) == 1, h); ok("the chime never holds the agent up", h["PermissionRequest"][0]["hooks"][0].get("async"))
    out = fire(m, f, "PermissionRequest", dict(tool_name="Bash", session_id="S", hook_event_name="PermissionRequest")); ok("PermissionRequest chimes and says nothing", m.ui()["sound"] == "true" and out == "", out); m.cli("restore")

def t_bigprompt():
    m = Mac("grace_seconds=1"); m.env["P"] = "x"; c = subprocess.Popen([T + "/" + HOST, f"cat '{m.h}/in' | '{BIN}' start --from-hook UserPromptSubmit --agent {HOST} --auto-pid; sleep 30"], env=m.env, start_new_session=True) if not m.write("in", json.dumps(dict(session_id="B", prompt="é" * 3000000))) else None; procs.append(c)
    ok("6 MB prompt registers its session", wait(lambda: "s:B " in m.ask("status"), 4), m.ask("status")); m.hook("done", "Stop", "B"); ok("and its Stop ends it", wait(lambda: not m.pid()) and m.pm() == m.orig)
    r = m.cli("start", "--from-hook", "UserPromptSubmit", "--agent", HOST, "--pid", str(c.pid), stdin="{}"); ok("input without a session id starts nothing", not m.pid() and r.returncode == 0)

def t_crashstop():
    m = Mac("grace_seconds=1"); m.hook("start", "UserPromptSubmit"); wait(lambda: m.pm() == GUARD); m.kill(signal.SIGKILL); time.sleep(.2); m.hook("done", "Stop")
    ok("the agent's stop repairs a crash", m.pm() == m.orig and m.read("s/snapshot.kv") is None and not m.pid(), m.pm())

def t_models():
    m = Mac("grace_seconds=1"); m.write("battery", "none=1"); m.cli("start", "--id", "a"); time.sleep(.5); a = sh("pmset", "-g", "assertions").stdout
    ok("desktop Mac: assertion, no pmset writes", f"pid {m.pid()}(" in a and not m.read("log") and "AC Power" in m.ask("energy"), m.read("log")); m.ask("toggle"); time.sleep(.5); m.cli("done", "--id", "a"); ok("desktop Mac quits", wait(lambda: not m.pid()) and m.pm() == m.orig)
    for name, orig in {"no Low Power Mode": dict(SleepDisabled=0, powernap=1), "only sleep": dict(SleepDisabled=0), "older portable": dict(SleepDisabled=0, powernap=0, proximitywake=1), "sleep already off": dict(ORIG, SleepDisabled=1)}.items():
        m = Mac("grace_seconds=1", orig=orig); m.cli("start", "--id", "a"); good = wait(lambda: m.pm()["SleepDisabled"] == 1); s = m.ask("energy"); m.ask("toggle"); time.sleep(.5); m.ask("toggle"); time.sleep(.5); m.cli("restore"); ok(f"{name}: guards and restores", good and "Admin" not in s and m.pm() == orig, (s, m.pm()))
    m = Mac("grace_seconds=1"); m.write("battery", "ac=0\npct=\n"); m.cli("start", "--id", "a"); time.sleep(.4); ok("battery without readings", "Battery" in m.ask("energy") and m.pid()); m.cli("restore")
    for name, body in {"fails": "exit 1", "is silent": "exit 0", "prints rubbish": "printf 'Battery Power:\\n lowpowermode x\\n \\377\\n powernap\\n'"}.items():
        m = Mac("grace_seconds=1"); m.write("bad", "#!/bin/sh\n" + body); os.chmod(m.h + "/bad", 0o755); m.env["LIDAGENT_TEST_PMSET"] = m.h + "/bad"; m.cli("start", "--id", "a"); time.sleep(.5); ok(f"pmset {name}: no crash", "session:" in m.ask("status")); m.cli("done", "--id", "a"); ok(f"pmset {name}: still quits", wait(lambda: not m.pid()))

def t_fuzz():
    m = Mac("grace_seconds=2"); m.cli("start", "--id", "keep"); wait(lambda: m.pm() == GUARD); app = m.pid(); path = m.h + "/s/ctl.sock"
    def raw(b, half=False):
        c = socket.socket(socket.AF_UNIX); c.settimeout(3)
        try: c.connect(path); c.sendall(b); half or c.shutdown(socket.SHUT_WR); return b"" if half else c.recv(4096)
        except OSError: return b""
        finally: c.close()
    odd = [b"", b"{", b"[]", b"null", b"\xff" * 5000, b'"x"', json.dumps(["a"] * 9999).encode(), b"[" * 60000, b"x" * 200000]
    odd += [json.dumps(dict(cmd=c, key=k, pid=p, grace=g, agent=a, all=1)).encode() for c, k, p, g, a in [("start", "z", 2**40, 0, 5), ("start", "z", -1, -9, "x"), ("start", "z", 0, 10**15, None), ("start", 7, 1, 1, "main"), ("start", "z", 1.5, "x", []), ("start", "z", 2**63, 1, "gemini"), ("limit", "nope", 1, 1, ""), ("limit", "", 1, 1, ""), ("done", "", 1, 1, ""), (None, None, None, None, None), ("shot", "", 1, 1, "")]]
    for b in odd: raw(b)
    with ThreadPoolExecutor(24) as ex: list(ex.map(lambda i: raw(os.urandom(i * 37 % 900), half=i % 5 == 0), range(300)))
    ok("rubbish on the socket: still running", m.pid() == app and "id:keep" in m.ask("status"), m.ask("status")); raw(json.dumps(dict(cmd="done", key="z")).encode())
    with ThreadPoolExecutor(12) as ex: list(ex.map(lambda i: (m.cli("start", "--id", str(i)), m.cli("done", "--id", str(i))), range(60)))
    s = m.ask("status"); ok("60 parallel sessions come and go", s.count("session:") == 1 and m.pid() == app, s); m.cli("done", "--id", "keep"); ok("then quits and restores", wait(lambda: not m.pid()) and m.pm() == m.orig, m.pm())
    for a in (["start"], ["done"], ["run"], ["start", "--pid"], ["start", "--pid", "99999999999"], ["start", "--id"], ["start", "--bogus"], ["done", "--grace", "x"], ["bogus"], ["chime"], ["status"], ["help"]): r = m.cli(*a); ok(f"odd arguments {a}", r.returncode in (0, 64), r)
    ok("none of them started it", not m.pid()); m.write("s/config.kv", "grace_seconds=-5\nlow_battery_cutoff=999\nefficiency_mode=maybe\n=\n\x00=1\nsetup_done\n"); m.write("s/snapshot.kv", "disablesleep=9\nmodified_disablesleep=1\nmodified_powernap=1\ngarbage"); m.cli("start", "--id", "a"); ok("damaged config and snapshot are survived", wait(lambda: m.pm() == GUARD), m.pm()); m.cli("restore"); ok("and it still restores", m.pm() == m.orig, m.pm())

def t_longhome():
    m = Mac("grace_seconds=1"); deep = m.h + "/" + "d" * 90; os.makedirs(deep); [shutil.move(f"{m.h}/{f}", deep) for f in ("s", "pm", "battery")]; m.h = m.env["LIDAGENT_TEST_HOME"] = deep
    m.cli("start", "--id", "a"); ok("home folder too long for a socket path", wait(lambda: m.pm() == GUARD) and "id:a" in m.cli("status").stdout, m.cli("status").stdout); m.cli("done", "--id", "a"); ok("quits", wait(lambda: not m.pid()) and m.pm() == m.orig)

def t_install():
    m = Mac("grace_seconds=9"); m.write("s/config.kv", "grace_seconds=9\n"); os.makedirs(m.h + "/Applications"); os.makedirs(m.h + "/.codex"); old = m.h + "/Applications/Lid Agent.app"; m.cli("setup"); wait(lambda: m.ask("ping")); first = m.pid()
    ok("offers to move itself", "[Move to Applications]" in m.ask("message"), m.ask("message")); m.env["LIDAGENT_TEST_INSTALLED"] = "1"; m.ask("move")
    ok("copy is installed and valid", wait(lambda: os.path.exists(old)) and sh("codesign", "--verify", "--strict", old).returncode == 0 and not os.path.exists(old + ".new")); ok("the copy opens, the first one quits", wait(lambda: m.pid() not in (0, first), 5) and sh("ps", "-o", "comm=", "-p", str(m.pid())).stdout.startswith(old), m.pid()); wait(lambda: m.ask("ping"))
    m.kill(signal.SIGTERM); wait(lambda: not m.pid()); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); busy = m.pid(); m.env.pop("LIDAGENT_TEST_INSTALLED"); w = subprocess.Popen([BIN, "--setup"], env=m.env); procs.append(w); time.sleep(1.2)
    ok("opening the disk image copy while it works shows a window", w.poll() is None); w.terminate(); w.wait(); ok("closing it leaves the guard alone", m.pm() == GUARD and m.pid() == busy and m.read("s/snapshot.kv")); m.cli("restore")
    m.write("s/config.kv", "grace_seconds=9\n"); m.env["LIDAGENT_TEST_INSTALLED"] = "1"; m.cli("setup"); ok("setup names the agents it found", wait(lambda: "ChatGPT / Codex" in m.ask("message")), m.ask("message")); m.ask("set-up")
    ok("setup hooks, links and explains Codex", wait(lambda: "/hooks" in m.ask("message")) and "lidagent" in (m.read(CODEX) or "") and os.path.islink(m.h + "/bin/lidagent"), m.ask("message")); m.kill(signal.SIGTERM); wait(lambda: not m.pid())
    m.env.pop("LIDAGENT_TEST_INSTALLED"); shutil.rmtree(old); os.makedirs(old + ".new/left"); m.cli("setup"); wait(lambda: m.ask("ping")); m.cli("start", "--id", "a"); wait(lambda: m.pm() == GUARD); m.env["LIDAGENT_TEST_INSTALLED"] = "1"; m.ask("move")
    ok("moving while an agent works restores first, and clears a half copy", wait(lambda: m.pm() == m.orig) and wait(lambda: os.path.exists(old)) and not os.path.exists(old + "/left") and sh("codesign", "--verify", "--strict", old).returncode == 0, m.pm()); wait(lambda: m.pid() and m.ask("ping")); m.kill(signal.SIGTERM); wait(lambda: not m.pid())
    shutil.rmtree(old); os.makedirs(old + "/Contents"); m.write("Applications/Lid Agent.app/keep", "x"); m.env.pop("LIDAGENT_TEST_INSTALLED"); m.cli("setup"); wait(lambda: m.ask("ping")); m.ask("move"); ok("never replaces something else", wait(lambda: "something else" in m.ask("message")) and m.read("Applications/Lid Agent.app/keep") == "x", m.ask("message")); m.kill(signal.SIGTERM)

def t_killed():
    m = Mac("grace_seconds=1"); ps = [sleeper() for _ in range(12)]; [m.cli("start", "--id", str(i), "--pid", str(p.pid)) for i, p in enumerate(ps)]
    for p in ps[:11]: p.kill(); p.wait(); time.sleep(.05)
    ok("agents killed one after another", wait(lambda: m.ask("status").count("session:") == 1), m.ask("status")); m.kill(signal.SIGTERM); ok("then SIGTERM still restores", wait(lambda: not m.pid()) and m.pm() == m.orig, m.pm())
    m.cli("start", "--id", "x", "--pid", str(ps[11].pid)); wait(lambda: m.pm() == GUARD); ps[11].kill(); ps[11].wait(); ok("the last one ends it", wait(lambda: not m.pid()) and m.pm() == m.orig, m.pm())

def t_soak():
    m = Mac("grace_seconds=1"); m.cli("start", "--id", "keep"); wait(lambda: m.pm() == GUARD); p = str(m.pid()); path = m.h + "/s/ctl.sock"
    def say(**k): c = socket.socket(socket.AF_UNIX); c.settimeout(5); c.connect(path); c.sendall(json.dumps(k).encode()); r = c.recv(99); c.close(); return r
    def size(): return len(sh("lsof", "-p", p).stdout.splitlines()), int(sh("ps", "-o", "rss=", "-p", p).stdout) / 1024
    def spin(n):
        for i in range(n):
            q = subprocess.Popen(["/bin/sleep", "9"]); say(cmd="start", key=f"s:{i}", pid=q.pid, agent="gemini"); say(cmd="toggle"); i % 2 or say(cmd="done", key=f"s:{i}"); q.kill(); q.wait()
    spin(60); time.sleep(2); files, mem = size(); spin(240); ok("killed agents are all dropped", wait(lambda: m.ask("status").count("session:") == 1, 20), m.ask("status")[:300]); time.sleep(1); f2, mem2 = size()
    ok(f"300 sessions: open files {files} -> {f2}, memory {mem:.0f} -> {mem2:.0f} MB", f2 <= files + 2 and mem2 < mem + 15, m.ask("status")[:300])
    leaks = re.search(r"(\d+) leaks? for (\d+) total leaked bytes", sh("leaks", p).stdout); ok(f"leaks: {leaks and leaks[0]}", leaks and int(leaks[2]) < 20000); m.cli("done", "--id", "keep"); ok("still quits and restores", wait(lambda: not m.pid(), 9) and m.pm() == m.orig, (m.ask("status"), m.ask("energy"), len(m.read("log").splitlines()), m.pm()))

def t_footprint():
    m = Mac(); m.cli("start", "--id", "a"); time.sleep(6); p = str(m.pid())
    cpu = lambda: sum(float(x) * 60 ** i for i, x in enumerate(reversed(sh("ps", "-o", "cputime=", "-p", p).stdout.strip().split(":"))))
    c = cpu(); time.sleep(8); d = cpu() - c
    foot = re.search(r"phys_footprint: (.*)", sh("footprint", p).stdout); rss = int(sh("ps", "-o", "rss=", "-p", p).stdout) / 1024
    th = len(sh("ps", "-M", p).stdout.strip().splitlines()) - 1; print(f"info  RSS {rss:.0f} MB, footprint {foot and foot[1]}, threads {th}, CPU {d:.2f}s in 8s"); names = sh("sample", p, "1", "-mayDie").stdout; ok("idle CPU ~0", d <= .02); ok("no socket or worker threads of ours", th <= 7 and "CFSocket" not in names); m.cli("restore")

if __name__ == "__main__":
    if sh("pgrep", "-f", "^/Applications/Lid Agent.app/Contents/MacOS/lidagent").stdout: sys.exit("Run `lidagent restore` first: the installed app clamps the agent running these tests, which skews them.")
    build(); only = sys.argv[1:]; todo = {}
    try:
        for n, f in list(globals().items()):
            if n.startswith("t_") and (not only or n[2:] in only): todo[n[2:]] = f
        def go(n):
            threading.current_thread().name = n
            try: todo[n]()
            except Exception as e: ok(f"finishes ({type(e).__name__} at line {e.__traceback__.tb_next.tb_lineno})", False, e)
        solo = [n for n in ("switches", "animation", "reduce", "footprint") if n in todo]  # these measure time
        with ThreadPoolExecutor(8) as ex: list(ex.map(go, [n for n in todo if n not in solo]))
        for n in solo: go(n)
    finally:
        for p in procs: p.kill()
        for x in sh("pgrep", "-f", "^" + T + "/").stdout.split(): os.kill(int(x), signal.SIGTERM)
        time.sleep(.5); shutil.rmtree(T, ignore_errors=True)
    print(f"\n{len(fails)} failed" + (": " + "; ".join(fails) if fails else "")); sys.exit(bool(fails))
