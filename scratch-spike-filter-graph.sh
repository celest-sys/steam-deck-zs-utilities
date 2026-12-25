#!/usr/bin/env bash
# Z's Utilities, ticket 001: can a PipeWire audioconvert filter graph hold a
# per-channel gain on the LCD Steam Deck's outputs?
#
# ON HOLD: run scratch-inventory.sh (ticket 010) first. This spike gets
# redesigned from what the inventory finds.
#
# Run on the Deck as the deck user. Over SSH from a PC while the Deck sits in
# Game Mode is best; see scratch-spike-checklist.md.
#
#   bash scratch-spike-filter-graph.sh           automated tests, then the guided checklist
#   bash scratch-spike-filter-graph.sh manual    guided checklist only
#   bash scratch-spike-filter-graph.sh check     read back the sinks (plays 3 s of noise), change nothing
#   bash scratch-spike-filter-graph.sh cleanup   remove spike graphs left on any sink
#
# Everything printed also goes to ~/zs-spike-<date>-<time>.log; paste that back.
# Every graph the script installs is removed again on exit, Ctrl-C or hang-up.
# Needs only what SteamOS ships: python3, pw-cli, pw-dump, pactl, paplay or pw-play.
set -u

if [ "$(id -u)" = 0 ]; then
  echo "Run this as the deck user, not as root." >&2
  exit 1
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

missing=""
for tool in python3 pw-cli pw-dump pactl; do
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
import array, fcntl, json, math, os, random, re, shutil, signal, subprocess, sys
import tempfile, threading, time, traceback, wave

BAL_ORDER = 9001  # spike-only filter-graph orders; nothing on SteamOS uses these
EQ_ORDER = 9000
PREFIX = "zsspike_"  # every spike graph node name starts with this
MANUAL_LEFT_GAIN = 0.1  # about -20 dB: unmistakable, yet the left side still plays
EQ_BANDS = [
    ("bq_lowshelf", 62, 0.707), ("bq_peaking", 125, 1.41), ("bq_peaking", 250, 1.41),
    ("bq_peaking", 500, 1.41), ("bq_peaking", 1000, 1.41), ("bq_peaking", 2000, 1.41),
    ("bq_peaking", 4000, 1.41), ("bq_highshelf", 8000, 0.707),
]
MUFFLED = [0, 0, 0, 0, 0, -12, -12, -12]  # cuts 2k, 4k and 8k Hz: clearly dull
QUESTIONS = {
    1: "Does the graph load on speaker, headphone, Bluetooth and HDMI sinks, with the right audible gain?",
    2: "Does the gain survive Steam's volume slider and the volume buttons?",
    3: "Which events drop it (output switch, sleep/resume, WirePlumber restart, reboot)?",
    4: "How can the plugin read back which graphs are installed on a node?",
    5: "Can control values be updated in place, and does a reload click?",
    6: "Does a one-channel EQ chain get duplicated per channel?",
    7: "Which sink properties identify HDMI/DisplayPort?",
    8: "Does anything clear node Props on its own?",
    9: "How does Steam's mono setting interact with the balance graph?",
}
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
MAC = re.compile(r"(?<![0-9A-Fa-f])(?:[0-9A-Fa-f]{2}[:_-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])")

START = time.time()
PLAYER = "paplay" if shutil.which("paplay") else "pw-play"
FINDINGS = {}
INSTALLED = {}  # (node serial, order) -> {"name", "seen"}; "seen" once read-back showed it
VOLUMES = []  # (sink name, raw volumes) to restore
PLAYERS = []
SOUNDS = {}
STOPPING = threading.Event()
TMP = None
LOG = None


class Stop(Exception):
    pass


class DumpError(Exception):
    pass


def on_signal(signum, frame):
    for sig in SIGNALS:  # a second signal must not interrupt the cleanup
        signal.signal(sig, signal.SIG_IGN)
    raise Stop(signal.Signals(signum).name)


# ---------- output ----------

def out(text=""):
    text = MAC.sub("XX:XX:XX:XX:XX:XX", text)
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


def finding(q, text):
    if text in FINDINGS.setdefault(q, []):
        return
    FINDINGS[q].append(text)
    out("  [Q%d] %s" % (q, text))


def ask(prompt):
    out(prompt)
    try:
        answer = input("> ").strip()
    except (EOFError, OSError):
        raise Stop("terminal closed")
    LOG.write("> %s\n" % answer)
    return answer


def heard(question):
    while True:
        answer = ask(question + "  (r = play again)")
        if answer.lower() != "r":
            return answer
        play(SOUNDS["noise"])


# ---------- commands ----------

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


def default_name():
    return run(["pactl", "get-default-sink"])[1].strip()


def get_volume(name):
    so = run(["pactl", "get-sink-volume", name])[1]
    return [int(v) for v in re.findall(r"(\d+) /", so.splitlines()[0] if so else "")]


# ---------- PipeWire state ----------

def dump():
    """Return pw-dump's objects. Retries; raises DumpError rather than return a false empty list."""
    for attempt in range(3):
        rc, so, se = run(["pw-dump"])
        try:
            objs = json.loads(so)
            break
        except ValueError:
            time.sleep(1)
    else:
        raise DumpError("pw-dump failed 3 times (rc=%d): %s" % (rc, se.strip()[:200]))
    for s in sinks(objs):  # remember which installed graphs a read-back has shown
        for order, shown in ((BAL_ORDER, value(s, PREFIX + "bal_l:Mult") is not None),
                             (EQ_ORDER, any(k.startswith(PREFIX + "eq") for g in s["graphs"] for k in g))):
            if shown and (s["serial"], order) in INSTALLED:
                INSTALLED[(s["serial"], order)]["seen"] = True
    return objs


def controls(entry):
    p = entry.get("params") or []
    return {p[i]: p[i + 1] for i in range(0, len(p) - 1, 2) if isinstance(p[i], str)}


def is_graph(entry):
    """A filter graph's Props entry holds only node:port control values."""
    c = controls(entry)
    return bool(c) and set(entry) == {"params"} and all(":" in k for k in c)


def sinks(objs):
    found = []
    for o in objs:
        info = o.get("info") or {}
        props = info.get("props") or {}
        if o.get("type") != "PipeWire:Interface:Node" or props.get("media.class") != "Audio/Sink":
            continue
        params = info.get("params") or {}
        pr = params.get("Props") or []
        chans = next((e["channelMap"] for e in pr if e.get("channelMap")), None)
        if not chans:
            chans = re.findall(r"[A-Z0-9]+", str(props.get("audio.position", "")))
        fg = [c["audioconvert.filter-graph"] for c in map(controls, pr) if "audioconvert.filter-graph" in c]
        found.append({
            "id": o["id"], "serial": props.get("object.serial"),
            "name": props.get("node.name", "?"), "desc": props.get("node.description", ""),
            "state": info.get("state"), "channels": list(chans), "props": props,
            "n_props": len(pr), "fg_value": fg[0] if fg else None,
            "graphs": [controls(e) for e in pr if is_graph(e)],
            "others": [sorted(e) for e in pr[1:] if not is_graph(e)],
            "propinfo": [x.get("name") for x in params.get("PropInfo") or [] if isinstance(x, dict)],
        })
    return found


def by_serial(objs, serial):
    for s in sinks(objs):
        if s["serial"] == serial:
            return s
    return None


def default_sink(objs):
    name = default_name()
    return next((s for s in sinks(objs) if s["name"] == name), None)


def ours(graph):
    return any(k.startswith(PREFIX) for k in graph)


def value(sink, key):
    for g in sink["graphs"]:
        if key in g:
            return g[key]
    return None


def graph_summary(sink):
    if not sink["graphs"]:
        return "none"
    parts = []
    for i, g in enumerate(sink["graphs"], 1):
        nodes = sorted({k.split(":")[0] for k in g})
        parts.append("#%d %s [%s]" % (i, "spike" if ours(g) else "FOREIGN", " ".join(nodes)))
    return "; ".join(parts)


def show(label, sink):
    if sink is None:
        out("  read-back %s: the sink is gone" % label)
        return
    note = "" if sink["state"] == "running" else " (not running: read-back unreliable)"
    out("  read-back %s: state=%s graphs: %s%s" % (label, sink["state"], graph_summary(sink), note))


# ---------- graphs ----------

def node(name, label, ctl):
    return "{ type = builtin name = %s label = %s control = { %s } }" % (
        name, label, " ".join("%s = %s" % (k, float(v)) for k, v in ctl))


def balance_graph(left, right):
    l, r = PREFIX + "bal_l", PREFIX + "bal_r"
    return ('{ nodes = [ %s %s ] inputs = [ "%s:In" "%s:In" ] outputs = [ "%s:Out" "%s:Out" ] }'
            % (node(l, "linear", [("Mult", left)]), node(r, "linear", [("Mult", right)]), l, r, l, r))


def eq_chain(tag, gains):
    names = [PREFIX + tag + "pre"] + [PREFIX + tag + "b%d" % (i + 1) for i in range(8)]
    nodes = [node(names[0], "linear", [("Mult", 1.0)])]
    for name, (label, freq, q), gain in zip(names[1:], EQ_BANDS, gains):
        nodes.append(node(name, label, [("Freq", freq), ("Q", q), ("Gain", gain)]))
    links = ['{ output = "%s:Out" input = "%s:In" }' % (a, b) for a, b in zip(names, names[1:])]
    return names, nodes, links


def eq_graph_shared(gains):
    _, nodes, links = eq_chain("eq_", gains)
    return "{ nodes = [ %s ] links = [ %s ] }" % (" ".join(nodes), " ".join(links))


def eq_graph_per_channel(gains):
    nl, nodes_l, links_l = eq_chain("eqL_", gains)
    nr, nodes_r, links_r = eq_chain("eqR_", gains)
    return ('{ nodes = [ %s ] links = [ %s ] inputs = [ "%s:In" "%s:In" ] outputs = [ "%s:Out" "%s:Out" ] }'
            % (" ".join(nodes_l + nodes_r), " ".join(links_l + links_r), nl[0], nr[0], nl[-1], nr[-1]))


def set_props(sink, body):
    """pw-cli set-param on the node that has the sink's serial now (ids get reused).
    Returns the pw-cli time in ms, or None on error."""
    now = by_serial(dump(), sink["serial"])
    if now is None:
        out("  %s (serial %s) is gone; set-param skipped" % (sink["name"], sink["serial"]))
        return None
    t = time.monotonic()
    rc, so, se = run(["pw-cli", "set-param", str(now["id"]), "Props", body])
    ms = (time.monotonic() - t) * 1000
    errors = [l.strip() for l in (so + se).splitlines() if "rror" in l]
    if rc != 0 or errors:
        out("  pw-cli set-param %s failed (rc=%d): %s" % (now["id"], rc, " | ".join(errors)[:300]))
        return None
    return ms


def install(sink, order, graph):
    size = len(graph.encode())
    if size >= 4096:
        out("  WARNING: graph is %d bytes; audioconvert truncates param strings at 4095" % size)
    # Record first: a signal during pw-cli may still leave the graph applied.
    INSTALLED.setdefault((sink["serial"], order), {"name": sink["name"], "seen": False})
    return set_props(sink, '{ params = [ "audioconvert.filter-graph.%d" %s ] }' % (order, json.dumps(graph)))


def remove(sink, order):
    ms = set_props(sink, '{ params = [ "audioconvert.filter-graph.%d" "" ] }' % order)
    if ms is not None:
        INSTALLED.pop((sink["serial"], order), None)
    return ms


def set_controls(sink, pairs):
    return set_props(sink, "{ params = [ %s ] }" % " ".join('"%s" %s' % (k, float(v)) for k, v in pairs))


# ---------- sound ----------

def make_sounds():
    global TMP
    TMP = tempfile.mkdtemp(prefix="zs-spike-")
    rate = 48000
    rnd = random.Random(1)
    b0 = b1 = b2 = 0.0
    noise = []
    for _ in range(rate * 3):  # pink noise, Paul Kellet's economy filter
        w = rnd.uniform(-1, 1)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        noise.append(b0 + b1 + b2 + w * 0.1848)
    peak = max(abs(x) for x in noise)
    noise = [0.25 * x / peak for x in noise]
    tone = [0.15 * math.sin(2 * math.pi * 440 * i / rate) for i in range(rate * 10)]
    for samples in (noise, tone):
        n = int(rate * 0.03)
        for i in range(n):
            samples[i] *= i / n
            samples[-1 - i] *= i / n
    for name, samples in (("noise", noise), ("tone", tone)):
        path = os.path.join(TMP, name + ".wav")
        w = wave.open(path, "wb")
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(array.array("h", (int(x * 32767) for x in samples for _ in (0, 1))).tobytes())
        w.close()
        SOUNDS[name] = path


def start_player(path):
    PLAYERS[:] = [p for p in PLAYERS if p.poll() is None]
    p = subprocess.Popen([PLAYER, path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    PLAYERS.append(p)
    return p


def play(path):
    start_player(path).wait()


def probe():
    """Play the noise on the default sink; dump PipeWire once that sink runs (up to 4 s)."""
    p = start_player(SOUNDS["noise"])
    end = time.monotonic() + 4
    time.sleep(0.5)
    while True:
        objs = dump()
        s = default_sink(objs)
        if (s and s["state"] == "running") or time.monotonic() > end:
            break
        time.sleep(0.3)
    p.wait()
    return objs


class Loop:
    """Repeat the noise clip in the background until end() is called."""

    def __init__(self):
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        while not (self.stop.is_set() or STOPPING.is_set()):
            p = start_player(SOUNDS["noise"])
            while p.poll() is None:
                if self.stop.is_set() or STOPPING.is_set():
                    p.terminate()
                    break
                time.sleep(0.1)

    def end(self):
        self.stop.set()
        self.thread.join(3)


def wait_suspended(serial, limit=20):
    """Wait, silent, for the sink to suspend. Returns (sink, whether it suspended)."""
    out("  waiting for the sink to go idle and suspend (up to %d s, no sound)..." % limit)
    end = time.monotonic() + limit
    while True:
        s = by_serial(dump(), serial)
        if s is None or s["state"] == "suspended" or time.monotonic() > end:
            return s, s is not None and s["state"] == "suspended"
        time.sleep(1)


# ---------- report sections ----------

def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return "n/a"


def versions():
    section("1. Versions")
    rel = {}
    for line in read("/etc/os-release").splitlines():
        k, _, v = line.partition("=")
        rel[k] = v.strip('"')
    out("OS: %s (VERSION_ID=%s BUILD_ID=%s VARIANT_ID=%s)" % (
        rel.get("PRETTY_NAME", "?"), rel.get("VERSION_ID", "?"), rel.get("BUILD_ID", "?"),
        rel.get("VARIANT_ID", "?")))
    product = read("/sys/class/dmi/id/product_name")
    out("Hardware: %s %s (Jupiter = LCD Deck, Galileo = OLED Deck)"
        % (read("/sys/class/dmi/id/sys_vendor"), product))
    if product != "Jupiter":
        out("WARNING: this is not an LCD Deck (Jupiter); results may not apply.")
    out("Kernel: " + lines_of(["uname", "-r"]))
    out("Python: " + sys.version.split()[0])
    out("PipeWire: " + lines_of(["pipewire", "--version"]))
    out("WirePlumber: " + lines_of(["wireplumber", "--version"]))
    out("pactl: " + lines_of(["pactl", "--version"]))
    out("pactl server: " + next((l.strip() for l in run(["pactl", "info"])[1].splitlines()
                                  if l.startswith("Server Name")), "n/a"))
    out("Player: " + PLAYER)
    out("WirePlumber mono setting: " + lines_of(["wpctl", "settings", "node.features.audio.mono"]))


SHOW_KEYS = re.compile(r"^(node\.(nick|description)|device\.|api\.|alsa\.|card\.|port\.|audio\."
                       r"|factory\.name|object\.path|priority\.)|filter")
HDMI_HINT = re.compile(r"hdmi|displayport|\bdp\b", re.I)


def print_sinks(objs, full):
    dname = default_name()
    pa = {}
    if full:
        try:
            pa = {p.get("name"): p for p in json.loads(run(["pactl", "-f", "json", "list", "sinks"])[1])}
        except ValueError:
            out("  (pactl -f json list sinks failed; port names missing)")
    devices = {o["id"]: o for o in objs if o.get("type") == "PipeWire:Interface:Device"}
    for s in sinks(objs):
        out("sink id=%s serial=%s %s%s" % (s["id"], s["serial"], s["name"],
                                          "   <== DEFAULT" if s["name"] == dname else ""))
        out("  description=%r state=%s channels=%s" % (s["desc"], s["state"], ",".join(s["channels"])))
        out("  filter graphs: %s%s" % (graph_summary(s), "" if s["state"] == "running"
                                       else " (not running: read-back unreliable)"))
        if not full:
            continue
        out("  Props entries: %d; non-graph entries after the first: %s" % (s["n_props"], s["others"] or "none"))
        hints = []
        for k in sorted(s["props"]):
            if SHOW_KEYS.search(k):
                out("  %s = %s" % (k, s["props"][k]))
            if HDMI_HINT.search("%s=%s" % (k, s["props"][k])):
                hints.append("%s=%s" % (k, s["props"][k]))
        dev = devices.get(s["props"].get("device.id"))
        if dev:
            dinfo = dev.get("info") or {}
            for k, v in sorted((dinfo.get("props") or {}).items()):
                if re.match(r"(device\.|api\.alsa\.card|api\.bluez5\.)", k):
                    out("  [device] %s = %s" % (k, v))
            dparams = dinfo.get("params") or {}
            for r in dparams.get("Route") or []:
                out("  [device route] name=%s description=%r direction=%s device=%s available=%s"
                    % (r.get("name"), r.get("description"), r.get("direction"), r.get("device"),
                       r.get("available")))
                if HDMI_HINT.search("%s %s" % (r.get("name"), r.get("description"))):
                    hints.append("route %s" % r.get("name"))
            for p in dparams.get("Profile") or []:
                out("  [device profile] %s" % p.get("name"))
        p = pa.get(s["name"])
        if p:
            ports = ", ".join(str(x.get("name")) for x in p.get("ports") or [])
            out("  [pactl] active_port=%s ports=%s" % (p.get("active_port"), ports))
        if hints:
            finding(7, "%s: %s" % (s["name"], "; ".join(hints)))


def scan_configs():
    hits = 0
    for d in ("/usr/share/wireplumber", "/etc/wireplumber", "~/.config/wireplumber",
              "/usr/share/pipewire", "/etc/pipewire", "~/.config/pipewire"):
        for root, _, files in os.walk(os.path.expanduser(d)):
            for f in sorted(files):
                path = os.path.join(root, f)
                try:
                    with open(path, errors="replace") as fh:
                        text = fh.read().splitlines()
                except OSError:
                    continue
                for n, line in enumerate(text, 1):
                    t = line.strip()
                    if "filter-graph" in t and not t.startswith("#") and hits < 40:
                        out("  %s:%d: %s" % (path, n, t[:160]))
                        hits += 1
    return hits


# ---------- automated part ----------

def auto():
    """Returns False when the default output cannot be tested."""
    section("3. Balance graph on the default sink")
    sink = default_sink(dump())
    if sink is None or sink["channels"] != ["FL", "FR"]:
        out("The default sink is missing or not stereo (%s)." % (sink and sink["channels"]))
        out("Switch the output to the speakers or headphones and run the script again.")
        return False
    serial = sink["serial"]
    out("Target: %s (id %s, serial %s)." % (sink["name"], sink["id"], serial))
    out("Set a comfortable volume first. The test sound is 3 seconds of soft noise,")
    out("the same on both sides. Headphones make left and right easiest to tell apart.")
    ask("Press Enter to play the baseline (no graph yet).")
    play(SOUNDS["noise"])
    heard("Baseline: does it sound centered, the same on both sides? (y/n, or describe)")

    out("")
    out("Installing a balance graph: left muted, right unchanged.")
    ms = install(sink, BAL_ORDER, balance_graph(0.0, 1.0))
    s = by_serial(probe(), serial)
    show("left muted", s)
    got = s and value(s, PREFIX + "bal_l:Mult")
    a = heard("LEFT should be silent and RIGHT normal. Is it? (y/n, or describe)")
    finding(1, "%s: set-param %s; read-back bal_l:Mult=%s; heard (left muted): %r"
            % (sink["name"], "ok" if ms is not None else "FAILED", got, a))

    out("")
    out("Loading the graph again at the same order: left at half gain (-6 dB).")
    install(sink, BAL_ORDER, balance_graph(0.5, 1.0))
    s = by_serial(probe(), serial)
    show("left half", s)
    a = heard("LEFT should now be quieter than RIGHT but clearly audible. Is it? (y/n, or describe)")
    finding(1, "%s: left half gain: heard %r" % (sink["name"], a))
    if s:
        n = sum(1 for g in s["graphs"] if ours(g))
        finding(4, "setting the same order again replaced the graph: %d spike graph(s) present, "
                   "bal_l:Mult=%s" % (n, value(s, PREFIX + "bal_l:Mult")))
        finding(4, "Props has %d entries: %d graph(s) holding node:port control values, other entries %s; "
                   "audioconvert.filter-graph reads %r; orders are not listed"
                % (s["n_props"], len(s["graphs"]), s["others"] or "none", s["fg_value"]))
        finding(4, "PropInfo names with the spike prefix: %s"
                % ([n for n in s["propinfo"] if n and n.startswith(PREFIX)] or "none"))

    out("")
    vols = get_volume(sink["name"])
    if vols:
        low = max(1, int(max(vols) * 0.8))
        out("Volume test: writing one flat volume %d (now %s), the way Steam sets volume." % (low, vols))
        VOLUMES.append((sink["name"], vols))
        run(["pactl", "set-sink-volume", sink["name"], str(low)])
        s = by_serial(probe(), serial)
        show("after flat volume write", s)
        after = s is not None and value(s, PREFIX + "bal_l:Mult") is not None
        a = heard("Volume is a bit lower now. Is LEFT still quieter than RIGHT? (y/n)")
        run(["pactl", "set-sink-volume", sink["name"]] + [str(v) for v in vols])
        VOLUMES.pop()
        s = by_serial(dump(), serial)
        kept = s is not None and value(s, PREFIX + "bal_l:Mult") is not None
        out("  volume restored to %s" % get_volume(sink["name"]))
        finding(2, "flat volume write through pactl (Steam's path): graph %s after the write, %s after "
                   "restoring; heard %r" % ("kept" if after else "GONE", "kept" if kept else "GONE", a))
    else:
        out("Could not read the sink volume; skipping the volume test.")

    out("")
    out("Idle test: the sink suspends after a few seconds without sound.")
    s, suspended = wait_suspended(serial)
    show("while suspended" if suspended else "sink did NOT suspend", s)
    seen = s and graph_summary(s)
    if suspended:
        s = by_serial(probe(), serial)
        show("after playback resumed", s)
        a = heard("After the suspend: is LEFT still quieter than RIGHT? (y/n)")
        finding(3, "sink idle-suspend and resume: graph %s afterwards; heard %r"
                % ("kept" if s and value(s, PREFIX + "bal_l:Mult") is not None else "GONE", a))
        finding(4, "read-back while suspended showed: %s" % seen)
    else:
        finding(3, "idle test not done: the sink did not suspend within 20 s (state=%s)" % (s and s["state"]))

    out("")
    out("Loading a graph while the sink is suspended (left at 0.25).")
    s, suspended = wait_suspended(serial)
    if suspended:
        install(sink, BAL_ORDER, balance_graph(0.25, 1.0))
        s = by_serial(dump(), serial)
        show("suspended, just loaded", s)
        before = s and value(s, PREFIX + "bal_l:Mult")
        s = by_serial(probe(), serial)
        show("after playback started", s)
        finding(4, "graph loaded while suspended: read-back bal_l:Mult=%s while suspended, %s once playing"
                % (before, s and value(s, PREFIX + "bal_l:Mult")))
    else:
        show("sink did NOT suspend", s)
        finding(4, "load-while-suspended test not done: the sink did not suspend (state=%s)"
                % (s and s["state"]))

    out("")
    out("In-place update: changing only the left Mult control to 1.0, no reload.")
    ms = set_controls(sink, [(PREFIX + "bal_l:Mult", 1.0)])
    s = by_serial(probe(), serial)
    show("after in-place update", s)
    a = heard("Both sides should now be EQUAL. Are they? (y/n)")
    finding(5, "in-place Mult update: set-param %s, read-back bal_l:Mult=%s; heard equal: %r"
            % ("ok" if ms is not None else "FAILED", s and value(s, PREFIX + "bal_l:Mult"), a))

    out("")
    out("Click test: a 10-second tone plays while the left gain switches 8 times")
    out("between full and half. Listen for clicks, pops, gaps or dropouts.")
    ask("Press Enter for run A (in-place control updates).")
    times_a = toggle_run(sink, inplace=True)
    a1 = ask("Run A: what did you hear at the switches? (describe)")
    ask("Press Enter for run B (full graph reload each time).")
    times_b = toggle_run(sink, inplace=False)
    a2 = ask("Run B: what did you hear at the switches? (describe)")
    a3 = ask("Which was smoother: A, B, or the same?")
    finding(5, "run A, in-place: pw-cli took %s ms; heard %r" % (times_a, a1))
    finding(5, "run B, reload: pw-cli took %s ms; heard %r" % (times_b, a2))
    finding(5, "smoother: %r" % a3)

    out("")
    out("Removing the balance graph (empty string at its order).")
    remove(sink, BAL_ORDER)
    s = by_serial(probe(), serial)
    show("after removal", s)
    finding(4, "empty string removed the graph: %s"
            % ("yes" if s and not any(ours(g) for g in s["graphs"]) else "NO"))

    section("4. EQ-style chain")
    out("Installing ONE chain (preamp + 8 biquads) with one input and one output.")
    out("It cuts 2k, 4k and 8k Hz by 12 dB, so the sound gets dull.")
    ms = install(sink, EQ_ORDER, eq_graph_shared(MUFFLED))
    s = by_serial(probe(), serial)
    show("one-channel chain", s)
    a6 = heard("Compared with the baseline: b = both sides dull the same, l = only left dull, "
               "r = only right dull, n = no change")
    finding(6, "one-channel chain: set-param %s, read-back eq_b6:Gain=%s; heard %r"
            % ("ok" if ms is not None else "FAILED", s and value(s, PREFIX + "eq_b6:Gain"), a6))

    out("")
    out("In-place biquad update: setting the three cuts to 0 dB without a reload.")
    keys = [PREFIX + "eq_b%d:Gain" % i for i in (6, 7, 8)]
    ms = set_controls(sink, [(k, 0.0) for k in keys])
    s = by_serial(probe(), serial)
    show("after in-place Gain update", s)
    a = heard("Did the sound go back to normal brightness? (y/n)")
    finding(5, "in-place biquad Gain update: set-param %s, read-back %s; heard %r"
            % ("ok" if ms is not None else "FAILED", [s and value(s, k) for k in keys], a))

    eq_graph = eq_graph_shared
    if not a6.lower().startswith("b"):
        out("")
        out("Trying explicit per-channel chains (one chain per side) instead.")
        eq_graph = eq_graph_per_channel
        remove(sink, EQ_ORDER)
        ms = install(sink, EQ_ORDER, eq_graph_per_channel(MUFFLED))
        s = by_serial(probe(), serial)
        show("per-channel chains", s)
        a = heard("Now: b = both sides dull the same, l = only left, r = only right, n = no change")
        finding(6, "explicit per-channel chains: set-param %s; heard %r"
                % ("ok" if ms is not None else "FAILED", a))

    out("")
    out("Both graphs at once: the dull EQ plus balance with left at half.")
    install(sink, EQ_ORDER, eq_graph(MUFFLED))
    install(sink, BAL_ORDER, balance_graph(0.5, 1.0))
    s = by_serial(probe(), serial)
    show("EQ + balance", s)
    if s:
        kinds = ["balance" if PREFIX + "bal_l:Mult" in g else "eq" if ours(g) else "foreign"
                 for g in s["graphs"]]
        finding(4, "with EQ at order %d and balance at order %d, Props lists graphs as %s"
                % (EQ_ORDER, BAL_ORDER, kinds))
    a = heard("Is it dull AND left quieter than right? (y/n)")
    finding(1, "EQ and balance together: heard %r" % a)
    remove(sink, EQ_ORDER)
    remove(sink, BAL_ORDER)
    s = by_serial(probe(), serial)
    show("after removing both", s)
    out("Graph text sizes (audioconvert limit 4095 bytes): balance %d, one-channel EQ %d, "
        "per-channel EQ %d" % (len(balance_graph(0.5, 1.0)), len(eq_graph_shared(MUFFLED)),
                               len(eq_graph_per_channel(MUFFLED))))
    return True


def toggle_run(sink, inplace):
    p = start_player(SOUNDS["tone"])
    time.sleep(1.5)
    times = []
    for i in range(8):
        left = 0.5 if i % 2 == 0 else 1.0
        if inplace:
            ms = set_controls(sink, [(PREFIX + "bal_l:Mult", left)])
        else:
            ms = install(sink, BAL_ORDER, balance_graph(left, 1.0))
        times.append(None if ms is None else int(ms))
        time.sleep(0.7)
    p.wait()
    return times


# ---------- guided checklist ----------

def restart_wireplumber():
    rc, so, se = run(["systemctl", "--user", "restart", "wireplumber"], timeout=30)
    out("  systemctl --user restart wireplumber: rc=%d %s" % (rc, (so + se).strip()[:200]))
    time.sleep(3)


STEPS = [
    dict(key="M1", qs=(2,), loop=True,
         text="Steam volume slider. Open the Quick Access menu and move the volume slider up high, "
              "then down to about 1-5 %, then back to a comfortable level. Noise plays in a loop "
              "meanwhile; listen whether LEFT stays much quieter at every level.",
         extra="Did Steam's slider behave normally (no jumping back, no fighting), and did LEFT stay "
               "quieter at every level, even the lowest? (describe)"),
    dict(key="M2", qs=(2,), loop=True,
         text="Volume buttons. Press volume down several times to near silence, then up to a "
              "comfortable level. Noise plays in a loop meanwhile.",
         extra="Did the buttons behave normally, and did LEFT stay quieter at every level? (describe)"),
    dict(key="M3", qs=(1, 3), full=True,
         text="Plug wired headphones into the headphone jack and put them on."),
    dict(key="M4", qs=(3,), text="Unplug the headphones (back to the speakers)."),
    dict(key="M5", qs=(1, 3), full=True,
         text="Connect Bluetooth headphones or a speaker and check that sound plays through it. "
              "Skip with s if you have none."),
    dict(key="M6", qs=(3,), text="Disconnect the Bluetooth device."),
    dict(key="M7", qs=(1, 3, 7), full=True,
         text="Connect a TV or monitor with speakers over HDMI or DisplayPort (dock or USB-C) and "
              "check that sound plays through it. Skip with s if you have none."),
    dict(key="M8", qs=(3,), text="Disconnect HDMI/DisplayPort."),
    dict(key="M9", qs=(9,), mono=True,
         text="Turn ON Steam's mono audio setting (look under Settings > Accessibility or "
              "Settings > Audio)."),
    dict(key="M10", qs=(9,), mono=True, text="Turn Steam's mono audio setting OFF again."),
    dict(key="M11", qs=(3,), action=restart_wireplumber,
         text="WirePlumber restart. The script runs 'systemctl --user restart wireplumber'; "
              "sound drops for a moment."),
    dict(key="M12", qs=(3, 8),
         text="Sleep and wake. Press the power button briefly, wait about 15 seconds, press it "
              "again to wake, then press Enter here. If your SSH session drops, see the checklist."),
]


def ensure_default(objs):
    """Put the test graph on the default sink if it is stereo and has none from this run.
    Only the default sink, so a sink chained behind another never gets it twice."""
    s = default_sink(objs)
    if s is None:
        out("  no default sink found")
        return None
    if s["channels"] != ["FL", "FR"]:
        out("  default sink %s is not stereo (%s): no graph" % (s["name"], ",".join(s["channels"])))
        return None
    if (s["serial"], BAL_ORDER) in INSTALLED:
        return None
    install(s, BAL_ORDER, balance_graph(MANUAL_LEFT_GAIN, 1.0))
    out("  installed the test graph on %s" % s["name"])
    return s


def track(objs, key):
    """Report, for every sink the test graph went on, whether it is still there."""
    current = {s["serial"]: s for s in sinks(objs)}
    by_name = {s["name"]: s for s in current.values()}
    kept, dropped, unsure = [], [], []
    for (serial, order), rec in sorted(INSTALLED.items(), key=lambda kv: str(kv[0])):
        if order != BAL_ORDER:
            continue
        name, s = rec["name"], current.get(serial)
        if s is None:
            new = by_name.get(name)
            dropped.append("%s (node gone%s)" % (name, ", back as serial %s" % new["serial"] if new else ""))
            del INSTALLED[(serial, order)]
        elif value(s, PREFIX + "bal_l:Mult") is not None:
            kept.append("%s (%s)" % (name, s["state"]))
        elif s["state"] != "running":
            unsure.append("%s (%s, graph not visible)" % (name, s["state"]))
        elif rec["seen"]:
            dropped.append("%s (SAME node, graph cleared)" % name)
            finding(8, "%s: graph cleared on live node %s without the node being recreated" % (key, name))
            del INSTALLED[(serial, order)]
        else:
            out("  %s: the test graph never showed up in a read-back (did not load?)" % name)
            finding(1, "%s: graph installed on %s never showed up in read-back" % (key, name))
            del INSTALLED[(serial, order)]
    out("  kept: %s" % (", ".join(kept) or "-"))
    out("  dropped: %s" % (", ".join(dropped) or "-"))
    if unsure:
        out("  not visible on an idle node: %s" % ", ".join(unsure))
    finding(3, "%s: kept on %s; dropped on %s%s" % (
        key, ", ".join(kept) or "-", ", ".join(dropped) or "-",
        "; not visible (idle) on " + ", ".join(unsure) if unsure else ""))


def run_step(step):
    out("")
    out("-- %s. %s" % (step["key"], step["text"]))
    looper = Loop() if step.get("loop") else None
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
    objs = probe()
    out("  default sink now: %s" % default_name())
    if step.get("mono"):
        out("  WirePlumber mono setting: " + lines_of(["wpctl", "settings", "node.features.audio.mono"]))
    track(objs, step["key"])
    print_sinks(objs, full=step.get("full", False))
    new = ensure_default(objs)
    if new:
        s = by_serial(probe(), new["serial"])
        show("new graph on %s" % new["name"], s)
        loaded = s is not None and value(s, PREFIX + "bal_l:Mult") is not None
        finding(1, "%s: graph on %s %s in read-back" % (step["key"], new["name"], "shows" if loaded else "does NOT show"))
    h = heard("Is LEFT much quieter than RIGHT on the current output? (y/n, or describe)")
    for q in step["qs"]:
        finding(q, "%s: heard on %s: %r" % (step["key"], default_name(), h))
    if step.get("extra"):
        e = ask(step["extra"])
        finding(step["qs"][0], "%s: %r" % (step["key"], e))


def manual():
    section("5. Guided checklist")
    out("This part needs Game Mode: Steam's volume slider, the volume buttons and Steam's mono")
    out("setting. For each step, do what it says, then press Enter here (s = skip the step).")
    out("The script then reads back the sinks, puts the test graph on the current output if it")
    out("has none and plays 3 seconds of noise. Test balance: LEFT at about -20 dB, RIGHT unchanged.")
    a = ask("Start the checklist now? (Enter = yes, n = no)")
    if a.lower().startswith("n"):
        return
    ensure_default(dump())
    for step in STEPS:
        run_step(step)
    FINDINGS["note"] = [ask("Anything else you noticed? (optional)")]


# ---------- cleanup and summary ----------

def cleanup(sweep):
    STOPPING.set()
    for p in PLAYERS:
        if p.poll() is None:
            p.terminate()
    for name, vols in VOLUMES:
        run(["pactl", "set-sink-volume", name] + [str(v) for v in vols])
        out("  restored the volume of %s to %s" % (name, vols))
    if not sweep:
        return
    try:
        failed = []
        for s in sinks(dump()):  # orders 9000/9001 are spike-only, so clearing them everywhere is safe
            for order in (BAL_ORDER, EQ_ORDER):
                if remove(s, order) is None:
                    failed.append("%s order %d" % (s["name"], order))
        time.sleep(0.5)
        left = [s["name"] for s in sinks(dump()) if any(ours(g) for g in s["graphs"])]
        out("  cleared orders %d and %d on every sink" % (BAL_ORDER, EQ_ORDER))
        out("  spike graphs still visible: %s" % (", ".join(left) or "none"))
        if failed or left:
            out("  WARNING: could not clear %s. Run 'bash scratch-spike-filter-graph.sh cleanup' or reboot."
                % ", ".join(failed + left))
    except DumpError as e:
        out("  WARNING: %s. Spike graphs may remain: run 'bash scratch-spike-filter-graph.sh cleanup' "
            "or reboot." % e)


def summary():
    section("6. Summary by open question")
    for q in sorted(QUESTIONS):
        out("Q%d. %s" % (q, QUESTIONS[q]))
        for f in FINDINGS.get(q) or ["(no result: step skipped or not run)"]:
            out("   - " + f)
    out("Reboot (Q3) is not tested here: run 'bash scratch-spike-filter-graph.sh check' after one.")
    out("User note: %r" % (FINDINGS.get("note") or [""])[0])


def journal():
    section("7. PipeWire journal lines about filter graphs since the start")
    since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(START - 5))
    rc, so, se = run(["journalctl", "--user", "--since", since, "--no-pager",
                      "-u", "pipewire", "-u", "wireplumber", "-u", "pipewire-pulse"])
    hits = [l for l in so.splitlines() if re.search(r"filter|graph|audioconvert", l, re.I)]
    for l in hits[-40:]:
        out("  " + l)
    if not hits:
        out("  none (journalctl rc=%d %s)" % (rc, se.strip()[:120]))


def check():
    section("3. Read-back with the default sink running")
    make_sounds()
    out("Playing 3 s of noise so the default output runs during the read-back.")
    for s in sinks(probe()):
        status = graph_summary(s) if s["state"] == "running" else (
            "unknown: the sink is %s, and read-back only works while it plays" % s["state"])
        out("  %s: %s" % (s["name"], status))


def main(mode):
    out("Z's Utilities spike, ticket 001. Started %s." % time.strftime("%Y-%m-%d %H:%M:%S %z"))
    out("Log file: " + LOG.name)
    if mode == "cleanup":
        return
    versions()
    section("2. Sinks")
    objs = dump()
    print_sinks(objs, full=True)
    out("")
    out("Filter graphs in PipeWire and WirePlumber config files:")
    if not scan_configs():
        out("  none found")
    finding(4, "graphs on sinks before the spike: %s"
            % ([(s["name"], s["state"], graph_summary(s)) for s in sinks(objs) if s["graphs"]] or "none"))
    if mode == "check":
        check()
        return
    make_sounds()
    if mode == "" and not auto():
        return
    manual()


def take_lock():
    """One changing run at a time: a stale run's cleanup would remove a newer run's graphs."""
    f = open(os.path.expanduser("~/.zs-spike.lock"), "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.seek(0)
        pid = f.read().strip() or "?"
        out("Another run of this script is still active (pid %s). Stop it first with: kill %s" % (pid, pid))
        out("It removes its graphs as it exits. Then start this script again.")
        sys.exit(1)
    f.seek(0)
    f.truncate()
    f.write(str(os.getpid()))
    f.flush()
    return f


mode = sys.argv[1] if len(sys.argv) > 1 else ""
if mode not in ("", "manual", "check", "cleanup"):
    print("usage: bash scratch-spike-filter-graph.sh [manual|check|cleanup]")
    sys.exit(2)
LOG = open(os.path.expanduser(time.strftime("~/zs-spike-%Y%m%d-%H%M%S.log")), "w", buffering=1)
for sig in SIGNALS:
    signal.signal(sig, on_signal)
lock = take_lock() if mode != "check" else None
try:
    main(mode)
except Stop as e:
    out("")
    out("Interrupted (%s)." % e)
except DumpError as e:
    out("Stopped: %s" % e)
except Exception:
    out(traceback.format_exc())
finally:
    for sig in SIGNALS:
        signal.signal(sig, signal.SIG_IGN)
    section("Cleanup")
    cleanup(sweep=mode != "check")
    if mode in ("", "manual"):
        summary()
        journal()
    if TMP:
        shutil.rmtree(TMP, ignore_errors=True)
    out("")
    out("Log saved to %s. Paste it back, or copy it to your PC with scp." % LOG.name)
PYEOF

exec python3 -I -c "$PY" "$@"
