#!/usr/bin/env bash
# Z's Utilities, ticket 001: stress-test filter-graph teardown on the Steam Deck.
#
# The second spike run crashed WirePlumber ("double free or corruption") when a
# filter graph was removed from a Bluetooth sink while another graph stayed on it.
# This script repeats each way of loading, updating, replacing and removing a
# graph on ONE sink you pick, and records which pattern crashes which process.
#
# Run it in Desktop Mode, as the deck user, when losing audio for a few seconds
# is fine: if PipeWire or WirePlumber crashes, systemd restarts it. Never run it
# in Game Mode or the nested desktop: a PipeWire crash there takes gamescope down.
#
#   bash scratch-stress-teardown.sh          all patterns, A to F
#   bash scratch-stress-teardown.sh A D      only the patterns named
#
# Patterns:
#   A  the plugin's design: one combined graph loaded once, 300 in-place updates, one removal
#   B  a lone graph loaded and removed, 30 times
#   C  a graph replaced at the same order, 30 times
#   D  two graphs, the lower order removed first (the second spike run's crash), 20 times
#   E  two graphs, the higher order removed first, 20 times
#   F  pattern D while the sink is suspended, 20 times (skipped if the sink does not suspend)
#
# Quiet noise plays on the chosen sink throughout, except during F. A crash ends
# that pattern; the run waits for the services and the sink to come back, then
# goes on with the next pattern. It stops after 3 crashes.
#
# Writes ~/zs-stress-<date>-<time>.log; paste that back.
set -u

if [ "$(id -u)" = 0 ]; then
  echo "Run this as the deck user, not as root." >&2
  exit 1
fi
if pgrep -x gamescope >/dev/null 2>&1 || pgrep -x gamescope-wl >/dev/null 2>&1; then
  echo "gamescope is running. Switch to Desktop Mode first (not the nested desktop):" >&2
  echo "a PipeWire crash in Game Mode takes gamescope, and Steam with it, down." >&2
  exit 1
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

missing=""
for tool in python3 pw-cli pw-dump; do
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
import array, fcntl, ipaddress, json, os, random, re, shutil, signal, socket, statistics, subprocess, sys
import tempfile, threading, time, traceback, wave

ORDER_HI = 9001  # a higher order runs first; nothing on the LCD Deck uses 9000 or 9001
ORDER_LO = 9000
PREFIX = "zsstress_"  # every graph node this script loads starts with this
SERVICES = ("pipewire", "wireplumber", "pipewire-pulse")
PATTERNS = {
    "A": "the plugin's design: one combined graph loaded once, 300 in-place updates, one removal",
    "B": "a lone graph loaded and removed, 30 times",
    "C": "a graph replaced at the same order, 30 times",
    "D": "two graphs, the lower order removed first, 20 times",
    "E": "two graphs, the higher order removed first, 20 times",
    "F": "pattern D while the sink is suspended, 20 times",
}
MAX_CRASHES = 3
PACE = 0.05  # seconds between operations, on top of about 20 ms per pw-cli call
EQ_BANDS = [
    ("bq_lowshelf", 62, 0.707), ("bq_peaking", 125, 1.41), ("bq_peaking", 250, 1.41),
    ("bq_peaking", 500, 1.41), ("bq_peaking", 1000, 1.41), ("bq_peaking", 2000, 1.41),
    ("bq_peaking", 4000, 1.41), ("bq_highshelf", 8000, 0.707),
]
CUT = [0, 0, 0, 0, 0, -12, -12, -12]
FLAT = [0] * 8
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
MAC = re.compile(r"(?<![0-9A-Fa-f])(?:[0-9A-Fa-f]{2}[:_-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])")
IPV4 = re.compile(r"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])")
IPV6_TOKEN = re.compile(r"(?<![0-9A-Za-z:.])[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[\w.-]+)?")
URL_CREDS = re.compile(r"(\w+://)[^\s/@]+@")
URL_QUERY = re.compile(r"(\w+://[^\s?#]+)[?#]\S*")
CRASH_HINT = re.compile(r"double free|corruption|dumped core|SEGV|ABRT|Main process exited|filter|audioconvert", re.I)
HOME = os.path.expanduser("~")
HOST = socket.gethostname()
PLAYER = "paplay" if shutil.which("paplay") else "pw-play"
START = time.time()

SINK = {}  # the sink under test
LOADED = set()  # orders this run may have loaded on SINK
PIDS = {}  # service -> main PID at the last check
OPLOG = []  # (time, label) of the last 40 operations
OPS = [0]
TIMES = []  # pw-cli ms in the current pattern
RESULTS = []
CRASHES = [0]
BAD_TEXT = set()  # places where pw-dump returned non-UTF-8 bytes, reported once each
LOOP = None
TMP = None
LOG = None


class Stop(Exception):
    pass


class Abort(Exception):
    pass


class DumpError(Exception):
    pass


class Crash(Exception):
    pass


class Failed(Exception):
    pass


class Skip(Exception):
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


def stamp(t):
    return "%s.%03d" % (time.strftime("%H:%M:%S", time.localtime(t)), int(t % 1 * 1000))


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
    """Return pw-dump's objects. Retries; raises DumpError rather than return a false empty list."""
    for attempt in range(3):
        rc, so, se = run(["pw-dump"])
        try:
            objs = json.loads(so)
        except ValueError:
            time.sleep(1)
            continue
        if "\ufffd" in so:
            report_bad_text(objs)
        return objs
    raise DumpError("pw-dump failed 3 times (rc=%d): %s" % (rc, se.strip()[:200]))


def report_bad_text(objs):
    """Log, once per place, where pw-dump returned bytes that are not UTF-8 (read as U+FFFD).
    After a graph removal this can be freed memory showing through, so the place matters."""
    def walk(v, path):
        if isinstance(v, dict):
            for k, x in v.items():
                yield from walk(x, path + [str(k)])
        elif isinstance(v, list):
            for i, x in enumerate(v):
                yield from walk(x, path + [str(i)])
        elif isinstance(v, str) and "\ufffd" in v:
            yield path, v
    for o in objs:
        name = ((o.get("info") or {}).get("props") or {}).get("node.name", "")
        for path, v in walk(o, []):
            where = "object %s %s %s" % (o.get("id"), name, "/".join(path))
            if where not in BAD_TEXT:
                BAD_TEXT.add(where)
                last = OPLOG[-1][1] if OPLOG else "before any operation"
                out("  WARNING: pw-dump returned non-UTF-8 bytes in %s (last operation: %s): %r"
                    % (where, last, v[:160]))


def sinks(objs):
    found = []
    for o in objs:
        info = o.get("info") or {}
        props = info.get("props") or {}
        if o.get("type") != "PipeWire:Interface:Node" or props.get("media.class") != "Audio/Sink":
            continue
        pr = (info.get("params") or {}).get("Props") or []
        chans = next((e["channelMap"] for e in pr if e.get("channelMap")), None)
        values = {}
        for e in pr:
            p = e.get("params") or []
            values.update({p[i]: p[i + 1] for i in range(0, len(p) - 1, 2) if isinstance(p[i], str)})
        found.append({
            "id": o["id"], "serial": props.get("object.serial"), "name": props.get("node.name", "?"),
            "desc": props.get("node.description", ""), "state": info.get("state"),
            "channels": list(chans or re.findall(r"[A-Z0-9]+", str(props.get("audio.position", "")))),
            "host": ("WirePlumber" if str(props.get("factory.name", "")).startswith("api.bluez5")
                     else "PipeWire daemon"),
            "timeout": props.get("session.suspend-timeout-seconds", 5),
            "values": {k: v for k, v in values.items() if k.startswith(PREFIX)},
        })
    return found


def find_sink(objs=None):
    """The sink under test as it is now, by serial; None if it is gone."""
    for s in sinks(objs if objs is not None else dump()):
        if s["serial"] == SINK["serial"]:
            return s
    return None


def service_pids():
    units = [s + ".service" for s in SERVICES]
    rc, so, _ = run(["systemctl", "--user", "show", "-p", "MainPID", "--value"] + units)
    vals = so.split()
    if rc == 0 and len(vals) == len(SERVICES) and "0" not in vals:
        return dict(zip(SERVICES, vals))
    found = {}  # no systemd user session: fall back to the newest process of each name
    for s in SERVICES:
        found[s] = run(["pgrep", "-n", "-x", "-u", str(os.getuid()), s])[1].strip() or "0"
    return found


# ---------- graphs ----------

def node(name, label, ctl):
    return "{ type = builtin name = %s label = %s control = { %s } }" % (
        name, label, " ".join("%s = %s" % (k, float(v)) for k, v in ctl))


def balance_graph(left, right):
    l, r = PREFIX + "bal_l", PREFIX + "bal_r"
    return ('{ nodes = [ %s %s ] inputs = [ "%s:In" "%s:In" ] outputs = [ "%s:Out" "%s:Out" ] }'
            % (node(l, "linear", [("Mult", left)]), node(r, "linear", [("Mult", right)]), l, r, l, r))


def chain(tag, mult, gains):
    names = [PREFIX + tag + "pre"] + [PREFIX + tag + "b%d" % (i + 1) for i in range(8)]
    nodes = [node(names[0], "linear", [("Mult", mult)])]
    for name, (label, freq, q), gain in zip(names[1:], EQ_BANDS, gains):
        nodes.append(node(name, label, [("Freq", freq), ("Q", q), ("Gain", gain)]))
    links = ['{ output = "%s:Out" input = "%s:In" }' % (a, b) for a, b in zip(names, names[1:])]
    return names, nodes, links


def eq_graph(gains):
    """One-input EQ chain; audioconvert runs a copy per channel."""
    _, nodes, links = chain("eq_", 1.0, gains)
    return "{ nodes = [ %s ] links = [ %s ] }" % (" ".join(nodes), " ".join(links))


def combined_graph(left, right, gains):
    """The plugin's design: per channel, a balance gain followed by the EQ, in one graph."""
    nl, a, la = chain("L_", left, gains)
    nr, b, lb = chain("R_", right, gains)
    return ('{ nodes = [ %s ] links = [ %s ] inputs = [ "%s:In" "%s:In" ] outputs = [ "%s:Out" "%s:Out" ] }'
            % (" ".join(a + b), " ".join(la + lb), nl[0], nr[0], nl[-1], nr[-1]))


def load_body(order, graph):
    return '{ params = [ "audioconvert.filter-graph.%d" %s ] }' % (order, json.dumps(graph))


def remove_body(*orders):
    return "{ params = [ %s ] }" % " ".join('"audioconvert.filter-graph.%d" ""' % o for o in orders)


def controls_body(pairs):
    return "{ params = [ %s ] }" % " ".join('"%s" %s' % (k, float(v)) for k, v in pairs)


# ---------- operations and crash detection ----------

def health(label):
    now = service_pids()
    gone = [s for s in SERVICES if now.get(s) != PIDS.get(s)]
    if gone:
        raise Crash("%s restarted or stopped; noticed after: %s" % (" and ".join(gone), label))


def op(label, body, load=None, unload=None):
    """One pw-cli set-param on the sink under test, then a crash check."""
    OPLOG.append((time.time(), label))
    del OPLOG[:-40]
    if load is not None:
        LOADED.add(load)  # record first: a signal during pw-cli may still leave it applied
    t = time.monotonic()
    rc, so, se = run(["pw-cli", "set-param", str(SINK["id"]), "Props", body])
    TIMES.append((time.monotonic() - t) * 1000)
    OPS[0] += 1
    if unload is not None:
        LOADED.discard(unload)
    time.sleep(PACE)
    health(label)
    errors = [l.strip() for l in (so + se).splitlines() if "rror" in l]
    if rc != 0 or errors or OPS[0] % 20 == 0:
        if find_sink() is None:
            raise Crash("the sink vanished; noticed after: %s" % label)
        if rc != 0 or errors:
            raise Failed("pw-cli failed at %s (rc=%d): %s" % (label, rc, " | ".join(errors)[:200]))


def load(label, order, graph):
    op(label, load_body(order, graph), load=order)


def remove(label, order):
    op(label, remove_body(order), unload=order)


def pattern_A():
    load("A load the combined graph", ORDER_HI, combined_graph(1.0, 1.0, FLAT))
    for i in range(300):
        gain = -6.0 if i % 3 == 0 else 0.0
        pairs = [(PREFIX + "L_pre:Mult", 0.5 if i % 2 == 0 else 1.0)]
        pairs += [(PREFIX + "%s_b%d:Gain" % (side, b), gain) for side in "LR" for b in (6, 7, 8)]
        op("A in-place update %d" % (i + 1), controls_body(pairs))
    s = find_sink() or {"values": {}}
    out("  read-back before removal: L_pre:Mult=%s (last written 1.0), L_b6:Gain=%s (last written 0.0)"
        % (s["values"].get(PREFIX + "L_pre:Mult"), s["values"].get(PREFIX + "L_b6:Gain")))
    remove("A remove the lone graph", ORDER_HI)


def pattern_B():
    for i in range(30):
        load("B load %d" % (i + 1), ORDER_HI, balance_graph(0.5, 1.0))
        remove("B remove %d" % (i + 1), ORDER_HI)


def pattern_C():
    for i in range(30):
        graph = balance_graph(0.5, 1.0) if i % 2 == 0 else combined_graph(0.5, 1.0, CUT)
        load("C %s %d" % ("load" if i == 0 else "replace", i + 1), ORDER_HI, graph)
    remove("C remove", ORDER_HI)


def two_graphs(tag, lower_first):
    for i in range(20):
        load("%s load balance at %d, cycle %d" % (tag, ORDER_HI, i + 1), ORDER_HI, balance_graph(0.5, 1.0))
        load("%s load EQ at %d, cycle %d" % (tag, ORDER_LO, i + 1), ORDER_LO, eq_graph(CUT))
        for order in ((ORDER_LO, ORDER_HI) if lower_first else (ORDER_HI, ORDER_LO)):
            remove("%s remove %d, cycle %d" % (tag, order, i + 1), order)


def pattern_F():
    if float(SINK["timeout"]) > 15:
        raise Skip("the sink only suspends after %s s idle" % SINK["timeout"])
    LOOP.pause()
    out("  sound off; waiting for the sink to suspend (up to 20 s)...")
    end = time.monotonic() + 20
    while True:
        s = find_sink()
        if s is None:
            raise Crash("the sink vanished while idle")
        if s["state"] == "suspended":
            break
        if time.monotonic() > end:
            raise Skip("the sink did not suspend within 20 s (state %s)" % s["state"])
        time.sleep(1)
    two_graphs("F", lower_first=True)
    out("  state after the cycles: %s" % (find_sink() or {}).get("state", "sink gone"))
    out("  sound on for 3 s to wake the sink")
    ensure_sound()
    time.sleep(3)
    health("F playback after the cycles")


RUN = {"A": pattern_A, "B": pattern_B, "C": pattern_C,
       "D": lambda: two_graphs("D", lower_first=True), "E": lambda: two_graphs("E", lower_first=False),
       "F": pattern_F}


def recover():
    """Wait for the services and the sink to come back; clear what survived the crash."""
    LOOP.pause()
    out("  waiting for the audio services and the sink to come back (up to 40 s)...")
    end = time.monotonic() + 40
    while time.monotonic() < end:
        time.sleep(2)
        now = service_pids()
        if "0" in now.values():
            continue
        try:
            objs = dump()
        except DumpError:
            continue
        s = next((x for x in sinks(objs) if x["name"] == SINK["name"]), None)
        if s is None:
            continue
        PIDS.update(now)
        if s["serial"] != SINK["serial"]:
            LOADED.clear()  # a new node: the graphs went with the old one
        SINK.update(id=s["id"], serial=s["serial"])
        if LOADED:
            out("  the sink survived; removing orders %s it may still hold" % sorted(LOADED))
            run(["pw-cli", "set-param", str(s["id"]), "Props", remove_body(*sorted(LOADED, reverse=True))])
            LOADED.clear()
            time.sleep(3)  # a crash takes about 1.5 s to show in systemd
            if service_pids() != now:
                CRASHES[0] += 1
                out("  that removal crashed a service too; waiting again")
                continue
        out("  back: %s, serial %s, services %s" % (s["name"], s["serial"], PIDS))
        return
    raise Abort("the audio services or the sink did not come back within 40 s")


def run_pattern(p):
    section("Pattern %s: %s" % (p, PATTERNS[p]))
    TIMES[:] = []
    first, t0, crashed = OPS[0], time.time(), False
    try:
        if p != "F":
            ensure_sound()
        RUN[p]()
        s = find_sink()
        if s is None:
            raise Crash("the sink vanished at the end of the pattern")
        status = "ok" + ("" if not s["values"] else "; read-back still shows %d of its controls" % len(s["values"]))
    except (Crash, DumpError) as e:
        CRASHES[0] += 1
        crashed = True
        status = "CRASH: %s" % e
        out("  " + status)
        out("  last operations before it was noticed (a crash takes about 1.5 s to show):")
        for t, label in OPLOG[-15:]:
            out("    %s  %s" % (stamp(t), label))
    except (Failed, Skip) as e:
        status = ("failed: " if isinstance(e, Failed) else "skipped: ") + str(e)
    timing = (", pw-cli median %.0f ms, max %.0f ms" % (statistics.median(TIMES), max(TIMES))) if TIMES else ""
    line = "%s, %d operations in %.1f s%s" % (status, OPS[0] - first, time.time() - t0, timing)
    RESULTS.append((p, line))
    out("  " + line)
    if crashed:
        recover()


# ---------- sound ----------

def make_sound():
    global TMP
    TMP = tempfile.mkdtemp(prefix="zs-stress-")
    rate, rnd = 48000, random.Random(1)
    b0 = b1 = b2 = 0.0
    noise = []
    for _ in range(rate * 10):  # pink noise, Paul Kellet's economy filter
        w = rnd.uniform(-1, 1)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        noise.append(b0 + b1 + b2 + w * 0.1848)
    peak = max(abs(x) for x in noise)
    path = os.path.join(TMP, "noise.wav")
    w = wave.open(path, "wb")
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(rate)
    w.writeframes(array.array("h", (int(0.05 * x / peak * 32767) for x in noise for _ in (0, 1))).tobytes())
    w.close()
    return path


class Loop:
    """Keep quiet noise playing on the sink under test while on."""

    def __init__(self, path):
        self.path, self.proc, self.started = path, None, 0.0
        self.on, self.quit = threading.Event(), threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def cmd(self):
        if PLAYER == "paplay":
            return [PLAYER, "--device=" + SINK["name"], self.path]
        return [PLAYER, "--target", SINK["name"], self.path]

    def run(self):
        while not self.quit.is_set():
            p = self.proc
            if not self.on.is_set():
                if p is not None:
                    if p.poll() is None:
                        p.terminate()
                        p.wait()
                    self.proc = None
            elif p is None or p.poll() is not None:
                if p is not None and time.monotonic() - self.started < 1:
                    time.sleep(1)  # the player failed at once (server restarting?); do not spin
                self.started = time.monotonic()
                self.proc = subprocess.Popen(self.cmd(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.1)

    def pid(self):
        p = self.proc
        return p.pid if p is not None else None

    def play(self):
        self.on.set()

    def pause(self):
        self.on.clear()
        end = time.monotonic() + 3
        while self.proc is not None and time.monotonic() < end:
            time.sleep(0.1)

    def end(self):
        self.pause()
        self.quit.set()
        self.thread.join(2)


def ensure_sound():
    """Start the noise and confirm it reaches the sink under test, which must be running."""
    LOOP.play()
    end = time.monotonic() + 6
    while time.monotonic() < end:
        time.sleep(0.5)
        objs = dump()
        s = find_sink(objs)
        if s is None:
            raise Crash("the sink vanished before the pattern started")
        nodes = {o["id"]: (o.get("info") or {}).get("props") or {}
                 for o in objs if o.get("type") == "PipeWire:Interface:Node"}
        for o in objs:
            i = o.get("info") or {}
            if o.get("type") != "PipeWire:Interface:Link" or i.get("input-node-id") != SINK["id"]:
                continue
            props = nodes.get(i.get("output-node-id"), {})
            if str(props.get("application.process.id")) == str(LOOP.pid()) and s["state"] == "running":
                return
    raise Failed("the test sound did not reach %s within 6 s" % SINK["name"])


# ---------- setup, cleanup and report ----------

def pick_sink():
    stereo = [s for s in sinks(dump()) if s["channels"] == ["FL", "FR"]]
    if not stereo:
        raise Abort("no stereo sink found")
    default = run(["pactl", "get-default-sink"])[1].strip()
    d = next((i for i, s in enumerate(stereo, 1) if s["name"] == default), 1)
    out("Stereo sinks:")
    for i, s in enumerate(stereo, 1):
        out("  %d. %s%s" % (i, s["desc"], "   <== default" if s["name"] == default else ""))
        out("     %s; runs in the %s; suspends after %s s idle" % (s["name"], s["host"], s["timeout"]))
        if s["values"]:
            out("     WARNING: already holds %d controls named %s*; run cleanup or reboot first"
                % (len(s["values"]), PREFIX))
    a = ask("Which sink? (number, Enter = %d)" % d)
    try:
        return stereo[(int(a) if a else d) - 1]
    except (ValueError, IndexError):
        raise Abort("no sink number %r" % a)


def cleanup():
    if LOOP:
        LOOP.end()
    if not SINK or not LOADED:
        out("  nothing left loaded")
        return
    try:
        s = find_sink()
    except DumpError as e:
        out("  WARNING: %s. Orders %s may remain on %s: reboot to clear them." % (e, sorted(LOADED), SINK["name"]))
        return
    if s is None:
        out("  the sink is gone; its graphs went with it")
        return
    before = service_pids()
    run(["pw-cli", "set-param", str(s["id"]), "Props", remove_body(*sorted(LOADED, reverse=True))])
    time.sleep(3)  # a crash takes about 1.5 s to show in systemd
    if service_pids() != before:
        out("  the cleanup removal of orders %s crashed a service; the graphs went with it" % sorted(LOADED))
    else:
        out("  removed orders %s" % sorted(LOADED))


def summary():
    section("Summary")
    if SINK:
        out("Sink: %s (%s), runs in the %s" % (SINK["desc"], SINK["name"], SINK["host"]))
    for p, line in RESULTS:
        out("  %s  %s" % (p, line))
        out("     (%s)" % PATTERNS[p])
    if not RESULTS:
        out("  no pattern finished")


def evidence():
    section("Crash evidence since the start")
    since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(START - 5))
    rc, so, se = run(["coredumpctl", "list", "--since", since, "--no-pager"])
    for l in (so or se).strip().splitlines():
        out("  " + l)
    for pid, exe in re.findall(r"\s(\d+)\s+\d+\s+\d+\s+SIG\w+\s+\S+\s+(\S+)", so):
        if not re.search(r"/(pipewire|wireplumber|gamescope)", exe):
            continue
        rc, info, se = run(["coredumpctl", "info", pid, "--no-pager"])
        lines = (info or se).splitlines()
        head = [l for l in lines if re.match(r"\s*(PID|Signal|Timestamp|Executable|Message):", l)]
        start = next((i for i, l in enumerate(lines) if "Stack trace of thread" in l), len(lines))
        stack = []
        for l in lines[start:start + 41]:
            if stack and not l.strip():
                break
            stack.append(l)
        out("-- coredumpctl info %s: header and crashing thread (rc=%d)" % (pid, rc))
        for l in head + stack:
            out("  " + l.strip())
    rc, so, se = run(["journalctl", "--user", "--since", since, "--no-pager", "-o", "short-precise",
                      "-u", "pipewire", "-u", "wireplumber", "-u", "pipewire-pulse"])
    hits = [l for l in so.splitlines() if CRASH_HINT.search(l) and not re.match(r"\s+#\d", l)]
    out("-- audio service journal lines about crashes or filter graphs (%d, last 40 shown)" % len(hits))
    for l in hits[-40:]:
        out("  " + l)


def main(patterns):
    global LOOP
    section("Setup")
    out("PipeWire: " + lines_of(["pipewire", "--version"]))
    out("WirePlumber: " + lines_of(["wireplumber", "--version"]))
    out("Player: " + PLAYER)
    sizes = {"balance": len(balance_graph(0.5, 1.0)), "EQ": len(eq_graph(CUT)),
             "combined": len(combined_graph(0.5, 1.0, CUT))}
    out("Graph sizes in bytes (audioconvert limit 4095): %s" % sizes)
    if max(sizes.values()) > 4095:
        raise Abort("a graph is over the 4095-byte limit")
    SINK.update(pick_sink())
    PIDS.update(service_pids())
    if "0" in PIDS.values():
        raise Abort("cannot see the main PID of every audio service: %s" % PIDS)
    out("Sink under test: %s (serial %s), runs in the %s" % (SINK["name"], SINK["serial"], SINK["host"]))
    out("Audio service PIDs: %s" % PIDS)
    out("Patterns: %s" % " ".join(patterns))
    a = ask("Start? If a service crashes, audio drops for a few seconds. (Enter = yes, n = no)")
    if a.lower().startswith("n"):
        return
    LOOP = Loop(make_sound())
    for p in patterns:
        if CRASHES[0] >= MAX_CRASHES:
            RESULTS.append((p, "not run: %d crashes already" % CRASHES[0]))
            continue
        run_pattern(p)


def take_lock():
    """One changing run at a time; shares the spike's lock so the two never overlap."""
    f = open(os.path.expanduser("~/.zs-spike.lock"), "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.seek(0)
        pid = f.read().strip() or "?"
        out("Another spike or stress run is still active (pid %s). Stop it first with: kill %s" % (pid, pid))
        sys.exit(1)
    f.seek(0)
    f.truncate()
    f.write(str(os.getpid()))
    f.flush()
    return f


args = [a.upper() for a in sys.argv[1:]]
if any(a not in PATTERNS for a in args):
    print("usage: bash scratch-stress-teardown.sh [A B C D E F]")
    sys.exit(2)
LOG = open(os.path.expanduser(time.strftime("~/zs-stress-%Y%m%d-%H%M%S.log")), "w", buffering=1)
out("Z's Utilities filter-graph teardown stress test, ticket 001. Started %s." % time.strftime("%Y-%m-%d %H:%M:%S %z"))
for sig in SIGNALS:
    signal.signal(sig, on_signal)
lock = take_lock()
try:
    main(args or list(PATTERNS))
except Stop as e:
    out("")
    out("Interrupted (%s)." % e)
except (Abort, DumpError) as e:
    out("Stopped: %s" % e)
except Exception:
    out(traceback.format_exc())
finally:
    for sig in SIGNALS:
        signal.signal(sig, signal.SIG_IGN)
    section("Cleanup")
    cleanup()
    summary()
    evidence()
    if TMP:
        shutil.rmtree(TMP, ignore_errors=True)
    out("")
    out("Log saved to %s. Paste it back, or copy it to your PC with scp." % LOG.name)
PYEOF

exec python3 -I -c "$PY" "$@"
