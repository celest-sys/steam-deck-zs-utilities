#!/usr/bin/env bash
# Z's Utilities, ticket 001: Game Mode checklist for the filter-graph balance.
#
# Answers the open questions that need Game Mode:
#   Q2  does the gain survive Steam's volume slider and the volume buttons?
#   Q3  which events drop it: output switches, a game playing, WirePlumber restart, sleep?
#   Q7  which sink properties identify HDMI/DisplayPort? (checks the guessed rule)
#   Q8  does anything clear the graph on its own?
# Mono (Q9) is not covered.
#
# Follows the PipeWire 1.6.8 rules from the stress test: each output gets the
# test graph at most once, into an empty slot; the script never replaces a
# graph and never touches an output that already holds someone else's graph.
# On exit it removes its graph from each output where it is the only one.
#
# Have ready: wired headphones, Bluetooth headphones, and a TV or monitor with
# speakers on HDMI or DisplayPort (dock or USB-C adapter). Steps for missing
# devices can be skipped.
#
# Run it over SSH from a PC while the Deck sits in Game Mode:
#   1. Once, in Desktop Mode, in Konsole: 'passwd' (only if the deck user has no
#      password yet), then 'sudo systemctl start sshd'. Note the Deck's IP address
#      (Settings > Internet, or 'ip -4 addr').
#   2. Switch to Game Mode. On the PC: ssh deck@<deck-ip>
#   3. bash scratch-gamemode-checklist.sh
#   4. Afterwards: 'sudo systemctl stop sshd'.
#
# Writes ~/zs-gamemode-<date>-<time>.log; paste that back.
set -u

if [ "$(id -u)" = 0 ]; then
  echo "Run this as the deck user, not as root." >&2
  exit 1
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

missing=""
for tool in python3 pw-cli pw-dump pactl wpctl; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if ! command -v paplay >/dev/null 2>&1 && ! command -v pw-play >/dev/null 2>&1; then
  missing="$missing paplay/pw-play"
fi
if [ -n "$missing" ]; then
  echo "Missing tools:$missing" >&2
  exit 1
fi

IFS= read -r -d '' PY <<'PYEOF' || true
import array, fcntl, ipaddress, json, os, random, re, shutil, signal, socket, subprocess, sys
import tempfile, threading, time, traceback, wave

ORDER = 9001  # nothing on the LCD Deck uses this order
PREFIX = "zsgame_"  # every graph node this script loads starts with this
LEFT = 0.1  # about -20 dB: unmistakable, yet the left side still plays
SERVICES = ("pipewire", "wireplumber", "pipewire-pulse")
HDMI = re.compile(r"hdmi|displayport", re.I)
HDMI_KEYS = ("node.name", "device.profile.name", "device.profile.description", "api.alsa.path")
Q7_KEYS = ("node.name", "node.description", "node.nick", "device.api", "device.profile.name",
           "device.profile.description", "api.alsa.path", "api.alsa.pcm.card", "alsa.card_name",
           "alsa.long_card_name", "alsa.driver_name", "alsa.name", "alsa.id", "object.path",
           "device.icon_name", "priority.session")
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
MAC = re.compile(r"(?<![0-9A-Fa-f])(?:[0-9A-Fa-f]{2}[:_-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])")
IPV4 = re.compile(r"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])")
IPV6_TOKEN = re.compile(r"(?<![0-9A-Za-z:.])[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[\w.-]+)?")
URL_CREDS = re.compile(r"(\w+://)[^\s/@]+@")
URL_QUERY = re.compile(r"(\w+://[^\s?#]+)[?#]\S*")
CRASH_HINT = re.compile(r"double free|corruption|dumped core|SEGV|ABRT|Main process exited", re.I)
HOME = os.path.expanduser("~")
HOST = socket.gethostname()
PLAYER = "paplay" if shutil.which("paplay") else "pw-play"
START = time.time()

LOADED = {}  # node serial -> sink name, for every node this run loaded its graph on
PIDS = {}
FINDINGS = {2: [], 3: [], 7: [], 8: []}
NOISE = None
TMP = None
LOG = None


class Stop(Exception):
    pass


class Abort(Exception):
    pass


def on_signal(signum, frame):
    for sig in SIGNALS:  # a second signal must not interrupt the cleanup
        signal.signal(sig, signal.SIG_IGN)
    raise Stop(signal.Signals(signum).name)


# ---------- output ----------

def ipv6(match):
    """Replace a token only if it parses as an IPv6 address (clock times and PCI ids do not)."""
    token = match.group(0)
    end = len(token)
    while end > 1:  # whole token first, then drop trailing '.' or ':' one at a time (keeps 'fe80::')
        try:
            ipaddress.IPv6Address(token[:end])
            return "<ip6>" + token[end:]
        except ValueError:
            if token[end - 1] not in ".:":
                return token
            end -= 1
    return token


def mask(text):
    """Hide Bluetooth addresses, IP addresses, URL credentials and queries, hostname and home path."""
    text = MAC.sub("XX:XX:XX:XX:XX:XX", text)
    text = URL_CREDS.sub(r"\1<creds>@", text)
    text = URL_QUERY.sub(r"\1?<query>", text)
    text = IPV6_TOKEN.sub(ipv6, text)  # before IPv4, so ::ffff:192.0.2.1 goes whole
    text = IPV4.sub("<ip>", text)
    if len(HOST) >= 3:
        text = text.replace(HOST, "<host>")
    if len(HOME) > 1:
        text = text.replace(HOME, "~")
    return text


def out(text=""):
    text = mask(text)
    try:
        print(text, flush=True)
    except OSError:
        pass
    LOG.write(text + "\n")


def section(title):
    out("")
    out("=" * 72)
    out(title)
    out("=" * 72)


def ask(prompt):
    out(prompt)
    try:
        a = input("> ").strip()
    except EOFError:
        a = ""
    LOG.write("> " + a + "\n")
    return a


def finding(q, text):
    FINDINGS[q].append(text)
    out("  [Q%d] %s" % (q, text))


# ---------- PipeWire ----------

def run(cmd, timeout=20):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.TimeoutExpired) as e:
        return -1, "", str(e)


def lines_of(cmd):
    rc, so, se = run(cmd)
    text = [l.strip() for l in (so or se).strip().splitlines() if l.strip()]
    return " / ".join(text) if text else "n/a (rc=%d)" % rc


def dump():
    for attempt in range(3):
        rc, so, se = run(["pw-dump"])
        try:
            return json.loads(so)
        except ValueError:
            time.sleep(1)
    raise Abort("pw-dump failed 3 times (rc=%d): %s" % (rc, se.strip()[:200]))


def is_graph(entry):
    """A filter graph's Props entry holds only node:port control values."""
    p = entry.get("params") or []
    keys = [p[i] for i in range(0, len(p) - 1, 2)]
    return bool(keys) and set(entry) == {"params"} and all(isinstance(k, str) and ":" in k for k in keys)


def is_hdmi(props):
    """Best guess, not yet confirmed on a Deck: an ALSA sink whose name, profile or device path
    says HDMI or DisplayPort (ACP names like ...hdmi-stereo, UCM names like ...HDMI1...)."""
    if props.get("device.api") != "alsa":
        return False
    return any(HDMI.search(str(props.get(k, ""))) for k in HDMI_KEYS)


def sinks(objs):
    found = []
    for o in objs:
        info = o.get("info") or {}
        props = info.get("props") or {}
        if o.get("type") != "PipeWire:Interface:Node" or props.get("media.class") != "Audio/Sink":
            continue
        pr = (info.get("params") or {}).get("Props") or []
        chans = next((e["channelMap"] for e in pr if e.get("channelMap")), None)
        graphs = [e["params"] for e in pr if is_graph(e)]
        ours = [g for g in graphs if any(str(k).startswith(PREFIX) for k in g[::2])]
        found.append({
            "id": o["id"], "serial": props.get("object.serial"), "name": props.get("node.name", "?"),
            "desc": props.get("node.description", ""), "state": info.get("state"),
            "channels": list(chans or re.findall(r"[A-Z0-9]+", str(props.get("audio.position", "")))),
            "host": ("WirePlumber" if str(props.get("factory.name", "")).startswith("api.bluez5")
                     else "PipeWire daemon"),
            "hdmi": is_hdmi(props), "ours": len(ours), "foreign": len(graphs) - len(ours),
            "left": next((g[i + 1] for g in ours for i in range(0, len(g) - 1, 2)
                          if g[i] == PREFIX + "bal_l:Mult"), None),
            "q7": {k: props[k] for k in Q7_KEYS if k in props},
        })
    return found


def by_serial(objs, serial):
    return next((s for s in sinks(objs) if s["serial"] == serial), None)


def default_name():
    return run(["pactl", "get-default-sink"])[1].strip()


def service_pids():
    units = [s + ".service" for s in SERVICES]
    rc, so, _ = run(["systemctl", "--user", "show", "-p", "MainPID", "--value"] + units)
    vals = so.split()
    if rc == 0 and len(vals) == len(SERVICES) and "0" not in vals:
        return dict(zip(SERVICES, vals))
    return {s: run(["pgrep", "-n", "-x", "-u", str(os.getuid()), s])[1].strip() or "0" for s in SERVICES}


def balance_graph(left, right):
    l, r = PREFIX + "bal_l", PREFIX + "bal_r"
    node = lambda name, mult: "{ type = builtin name = %s label = linear control = { Mult = %s } }" % (name, float(mult))
    return ('{ nodes = [ %s %s ] inputs = [ "%s:In" "%s:In" ] outputs = [ "%s:Out" "%s:Out" ] }'
            % (node(l, left), node(r, right), l, r, l, r))


def set_param(sink, body, what):
    rc, so, se = run(["pw-cli", "set-param", str(sink["id"]), "Props", body])
    errors = [l.strip() for l in (so + se).splitlines() if "rror" in l]
    if rc != 0 or errors:
        out("  pw-cli failed to %s on %s (rc=%d): %s" % (what, sink["name"], rc, " | ".join(errors)[:200]))
        return False
    return True


# ---------- sound ----------

def make_noise():
    global TMP
    TMP = tempfile.mkdtemp(prefix="zs-gamemode-")
    rate, rnd = 48000, random.Random(1)
    b0 = b1 = b2 = 0.0
    noise = []
    for _ in range(rate * 3):  # pink noise, Paul Kellet's economy filter
        w = rnd.uniform(-1, 1)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        noise.append(b0 + b1 + b2 + w * 0.1848)
    peak = max(abs(x) for x in noise)
    n = int(rate * 0.03)
    for i in range(n):  # fade in and out: no click at the edges
        noise[i] *= i / n
        noise[-1 - i] *= i / n
    path = os.path.join(TMP, "noise.wav")
    w = wave.open(path, "wb")
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(rate)
    w.writeframes(array.array("h", (int(0.25 * x / peak * 32767) for x in noise for _ in (0, 1))).tobytes())
    w.close()
    return path


def player(sink_name):
    if PLAYER == "paplay":
        cmd = [PLAYER, "--device=" + sink_name, NOISE]
    else:
        cmd = [PLAYER, "--target", sink_name, NOISE]
    return subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def probe(name):
    """Play 3 s of noise on the named sink; dump PipeWire once our stream reaches it and it runs.
    Returns (objs, whether the noise was confirmed on that sink)."""
    p = player(name)
    end = time.monotonic() + 4
    reached, objs = False, []
    while time.monotonic() < end:
        time.sleep(0.4)
        objs = dump()
        sink = next((s for s in sinks(objs) if s["name"] == name), None)
        nodes = {o["id"]: (o.get("info") or {}).get("props") or {}
                 for o in objs if o.get("type") == "PipeWire:Interface:Node"}
        reached = sink is not None and sink["state"] == "running" and any(
            o.get("type") == "PipeWire:Interface:Link"
            and (o.get("info") or {}).get("input-node-id") == sink["id"]
            and str(nodes.get((o.get("info") or {}).get("output-node-id"), {}).get("application.process.id")) == str(p.pid)
            for o in objs)
        if reached:
            break
    p.wait()
    return objs, reached


class Loop:
    """Repeat the noise on one sink in the background until end() is called."""

    def __init__(self, name):
        self.name, self.stop = name, threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        while not self.stop.is_set():
            p = player(self.name)
            while p.poll() is None:
                if self.stop.is_set():
                    p.terminate()
                    break
                time.sleep(0.1)

    def end(self):
        self.stop.set()
        self.thread.join(3)


def heard(question):
    while True:
        player(default_name()).wait()
        a = ask(question + "  (r = play again)")
        if a.lower() != "r":
            return a


# ---------- the checks ----------

def check_services(key):
    now = service_pids()
    changed = [s for s in SERVICES if now.get(s) != PIDS.get(s)]
    if changed:
        finding(3, "%s: %s restarted (PIDs %s -> %s)" % (key, " and ".join(changed), PIDS, now))
        PIDS.update(now)


def track(objs, key):
    """Report, for every node the graph went on, whether it is still there."""
    for serial, name in sorted(LOADED.items(), key=lambda kv: str(kv[0])):
        s = by_serial(objs, serial)
        if s is None:
            finding(3, "%s: %s: node gone (serial %s); its graph went with it" % (key, name, serial))
            del LOADED[serial]
            continue
        if s["channels"] != ["FL", "FR"]:
            out("  WARNING: %s is now %s, not stereo; removing the test graph" % (name, ",".join(s["channels"])))
            if set_param(s, '{ params = [ "audioconvert.filter-graph.%d" "" ] }' % ORDER, "remove the graph"):
                del LOADED[serial]
            continue
        if s["ours"]:
            finding(3, "%s: %s: graph kept (left Mult %s, node %s)" % (key, name, s["left"], s["state"]))
        elif s["state"] == "running":
            finding(3, "%s: %s: graph GONE from the same node" % (key, name))
            finding(8, "%s: the graph vanished from %s while the node stayed (serial %s)" % (key, name, serial))
            del LOADED[serial]
        else:
            finding(3, "%s: %s: not visible while %s; read-back unreliable" % (key, name, s["state"]))


def ensure_default(key):
    """Load the test graph on the default sink if it has none, once per node, never a replace.
    Returns the default sink as read back, or None."""
    name = default_name()
    objs, reached = probe(name)
    s = next((x for x in sinks(objs) if x["name"] == name), None)
    if s is None:
        out("  default sink %r not found" % name)
        return None
    out("  current output: %s (%s, runs in the %s; HDMI/DP by the guessed rule: %s)"
        % (s["desc"], s["name"], s["host"], "yes" if s["hdmi"] else "no"))
    if not reached:
        out("  WARNING: the test noise did not reach this output within 4 s; read-back unreliable, no graph loaded")
        return s
    if s["ours"] or s["serial"] in LOADED:
        return s  # loaded before; track() reports its state
    if s["channels"] != ["FL", "FR"]:
        out("  not stereo (%s): no graph" % ",".join(s["channels"]))
        return s
    if s["foreign"]:
        out("  holds %d graph(s) from someone else: no graph (removing ours later could crash PipeWire 1.6.8)"
            % s["foreign"])
        return s
    body = '{ params = [ "audioconvert.filter-graph.%d" %s ] }' % (ORDER, json.dumps(balance_graph(LEFT, 1.0)))
    LOADED[s["serial"]] = s["name"]  # record first: a signal during pw-cli may still leave it applied
    if not set_param(s, body, "load the graph"):
        del LOADED[s["serial"]]
        return s
    objs, _ = probe(name)
    now = by_serial(objs, s["serial"])
    out("  %s: test graph loaded; read-back left Mult = %s" % (key, now["left"] if now else "node gone"))
    return now or s


def restart_wireplumber():
    rc, so, se = run(["systemctl", "--user", "restart", "wireplumber"], timeout=30)
    out("  systemctl --user restart wireplumber: rc=%d %s" % (rc, (so + se).strip()[:200]))
    time.sleep(4)
    PIDS["wireplumber"] = service_pids().get("wireplumber")  # an expected restart, not a crash


STEPS = [
    dict(key="G1", q=2, loop=True,
         text="Steam volume slider. Open the Quick Access menu and move the volume slider up high, "
              "then down to about 1-5 %, then back to a comfortable level. Noise plays in a loop "
              "meanwhile: listen whether LEFT stays much quieter at every level.",
         extra="Did the slider behave normally (no jumping back), and did LEFT stay quieter at every "
               "level, even the lowest? (describe)"),
    dict(key="G2", q=2, loop=True,
         text="Volume buttons. Press volume down several times to near silence, then up to a "
              "comfortable level. Noise plays in a loop meanwhile.",
         extra="Did the buttons behave normally, and did LEFT stay quieter at every level? (describe)"),
    dict(key="G3", q=3, text="Plug wired headphones into the headphone jack and put them on."),
    dict(key="G4", q=3, text="Unplug the headphones (back to the speakers)."),
    dict(key="G5", q=3, text="Connect the Bluetooth headphones and check that sound plays through "
                             "them. Skip with s if you have none."),
    dict(key="G6", q=3, q7=True,
         text="Connect the TV or monitor over HDMI or DisplayPort if it is not connected yet. In "
              "Steam's output picker (Quick Access > Audio, or Settings > Audio > Output device), "
              "choose the TV. Skip with s if you have no display with speakers."),
    dict(key="G7", q=3, text="In Steam's output picker, switch back to the Bluetooth headphones. "
                             "Skip with s if you have none."),
    dict(key="G8", q=3, text="Unplug HDMI/DisplayPort while the Deck stays awake. Skip with s if "
                             "you skipped G6."),
    dict(key="G9", q=3, text="Disconnect the Bluetooth headphones (back to the speakers)."),
    dict(key="G10", q=8, text="Start any game or video with sound, let it play for about a minute, "
                              "then quit it and come back here."),
    dict(key="G11", q=3, action=restart_wireplumber,
         text="WirePlumber restart. The script runs 'systemctl --user restart wireplumber'; sound "
              "drops for a moment."),
    dict(key="G12", q=8, text="Sleep and wake. Press the power button briefly, wait about 15 seconds, "
                              "press it again to wake, then press Enter here. If SSH dropped, log in "
                              "again and start the script once more; the log so far is saved."),
]


def run_step(step):
    out("")
    out("-- %s. %s" % (step["key"], step["text"]))
    looper = Loop(default_name()) if step.get("loop") else None
    try:
        a = ask("Press Enter %s (s = skip)." % ("to run it" if step.get("action") else "when done"))
    finally:
        if looper:
            looper.end()
    if a.lower() == "s":
        out("  skipped")
        return
    if step.get("action"):
        step["action"]()
    time.sleep(2)
    check_services(step["key"])
    objs, _ = probe(default_name())
    track(objs, step["key"])
    s = ensure_default(step["key"])
    h = heard("Is LEFT much quieter than RIGHT on the current output? (y/n, or describe)")
    finding(step["q"], "%s: heard on %s: %r" % (step["key"], default_name(), h))
    if step.get("extra"):
        finding(step["q"], "%s: %r" % (step["key"], ask(step["extra"])))
    if step.get("q7"):
        where = ask("Is the sound coming from the TV or monitor? (y/n, or describe)")
        finding(7, "%s: current output %s; guessed rule says HDMI/DP: %s; sound from the TV: %r"
                % (step["key"], s["name"] if s else "?", ("yes" if s["hdmi"] else "no") if s else "?", where))
        for o in sinks(dump()):
            finding(7, "%s: %s: guessed HDMI/DP %s; %s" % (step["key"], o["desc"], "yes" if o["hdmi"] else "no",
                                                           json.dumps(o["q7"], sort_keys=True)))


# ---------- setup, cleanup and report ----------

def main():
    global NOISE
    section("Setup")
    out("PipeWire: " + lines_of(["pipewire", "--version"]))
    out("WirePlumber: " + lines_of(["wireplumber", "--version"]))
    out("SSH session: %s" % ("yes" if os.environ.get("SSH_CONNECTION") else "no"))
    gamescope = run(["pgrep", "-x", "gamescope-wl"])[0] == 0 or run(["pgrep", "-x", "gamescope"])[0] == 0
    out("gamescope running (Game Mode): %s" % ("yes" if gamescope else "no"))
    if not gamescope:
        out("WARNING: these steps need Game Mode. Switch to Game Mode and run this over SSH.")
    mono = lines_of(["wpctl", "settings", "node.features.audio.mono"])
    out("WirePlumber mono setting: " + mono)
    if re.search(r"Value:\s*true", mono):
        raise Abort("Steam's mono setting is on. Turn it off first: graphs on mono outputs are not proven safe.")
    PIDS.update(service_pids())
    out("Audio service PIDs: %s" % PIDS)
    out("Outputs:")
    default = default_name()
    for s in sinks(dump()):
        out("  %s%s" % (s["desc"], "   <== current" if s["name"] == default else ""))
        out("     %s; %s; runs in the %s; HDMI/DP by the guessed rule: %s"
            % (s["name"], ",".join(s["channels"]), s["host"], "yes" if s["hdmi"] else "no"))
    out("")
    out("For each step, do what it says on the Deck, then press Enter here (s = skip).")
    out("The script then checks the graph on every output it went on, puts it on the current")
    out("output if that has none, and plays 3 s of noise. Test balance: LEFT at about -20 dB.")
    out("Do not touch Steam's mono setting during the run.")
    if ask("Start? (Enter = yes, n = no)").lower().startswith("n"):
        return
    NOISE = make_noise()
    ensure_default("start")
    h = heard("Baseline with the test graph: is LEFT much quieter than RIGHT? (y/n, or describe)")
    finding(3, "start: heard on %s: %r" % (default_name(), h))
    for step in STEPS:
        run_step(step)
    note = ask("Anything else you noticed? (optional)")
    if note:
        finding(8, "note: %r" % note)


def cleanup():
    if not LOADED:
        out("  nothing left loaded")
        return
    objs = dump()
    for serial, name in LOADED.items():
        s = by_serial(objs, serial)
        if s is None:
            out("  %s: node gone; its graph went with it" % name)
        elif s["foreign"]:
            # never happens (no graph goes on such a node), but removal next to another graph crashes 1.6.8
            set_param(s, '{ params = [ "%sbal_l:Mult" 1.0 ] }' % PREFIX, "neutralize the graph")
            out("  %s: holds another graph, so the test graph was set neutral, not removed" % name)
        elif set_param(s, '{ params = [ "audioconvert.filter-graph.%d" "" ] }' % ORDER, "remove the graph"):
            out("  %s: test graph removed" % name)
    time.sleep(3)  # a crash takes about 1.5 s to show in systemd
    now = service_pids()
    if now != PIDS:
        out("  WARNING: a service restarted during cleanup: %s -> %s" % (PIDS, now))


def summary():
    section("Summary by open question")
    titles = {2: "Does the gain survive Steam's volume slider and the volume buttons?",
              3: "Which events drop it?",
              7: "Which sink properties identify HDMI/DisplayPort?",
              8: "Does anything clear the graph on its own?"}
    for q in (2, 3, 7, 8):
        out("Q%d. %s" % (q, titles[q]))
        for line in FINDINGS[q] or ["(no result: step skipped or not run)"]:
            out("   - " + line)


def evidence():
    section("Crash evidence since the start")
    since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(START - 5))
    rc, so, se = run(["coredumpctl", "list", "--since", since, "--no-pager"])
    for l in (so or se).strip().splitlines():
        out("  " + l)
    rc, so, se = run(["journalctl", "--user", "--since", since, "--no-pager", "-o", "short-precise",
                      "-u", "pipewire", "-u", "wireplumber", "-u", "pipewire-pulse"])
    hits = [l for l in so.splitlines() if CRASH_HINT.search(l) and not re.match(r"\s+#\d", l)]
    out("-- audio service journal lines about crashes (%d, last 20 shown)" % len(hits))
    for l in hits[-20:]:
        out("  " + l)


def take_lock():
    """One changing run at a time; shares the spike's lock so these scripts never overlap."""
    f = open(os.path.expanduser("~/.zs-spike.lock"), "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.seek(0)
        pid = f.read().strip() or "?"
        out("Another spike, stress or checklist run is still active (pid %s). Stop it first with: kill %s" % (pid, pid))
        sys.exit(1)
    f.seek(0)
    f.truncate()
    f.write(str(os.getpid()))
    f.flush()
    return f


LOG = open(os.path.expanduser(time.strftime("~/zs-gamemode-%Y%m%d-%H%M%S.log")), "w", buffering=1)
out("Z's Utilities Game Mode checklist, ticket 001. Started %s." % time.strftime("%Y-%m-%d %H:%M:%S %z"))
for sig in SIGNALS:
    signal.signal(sig, on_signal)
lock = take_lock()
try:
    main()
except Stop as e:
    out("")
    out("Interrupted (%s)." % e)
except Abort as e:
    out("Stopped: %s" % e)
except Exception:
    out(traceback.format_exc())
finally:
    for sig in SIGNALS:
        signal.signal(sig, signal.SIG_IGN)
    section("Cleanup")
    try:
        cleanup()
    except Exception:
        out(traceback.format_exc())
    summary()
    evidence()
    if TMP:
        shutil.rmtree(TMP, ignore_errors=True)
    out("")
    out("Log saved to %s. Paste it back, or copy it to your PC with scp." % LOG.name)
PYEOF

exec python3 -I -c "$PY" "$@"
