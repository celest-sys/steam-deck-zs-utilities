#!/usr/bin/env bash
# Z's Utilities, ticket 010: read-only inventory of the Steam Deck's audio stack.
#
# Changes nothing: no filter graphs, no volume changes, no sound, no restarts.
# Run it in Game Mode over SSH or in Desktop Mode, not in the nested desktop.
#
#   bash scratch-inventory.sh [label]   label names the output state: speakers, headphones, bt, hdmi
#
# Writes ~/zs-inventory-<date>-<time>[-label].log (paste this back) and a
# matching .pw-dump.json with the full PipeWire state (send it if asked).
# Bluetooth addresses are masked in both.
set -u

if [ "$(id -u)" = 0 ]; then
  echo "Run this as the deck user, not as root." >&2
  exit 1
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if ! command -v python3 >/dev/null 2>&1; then
  echo "Missing tool: python3" >&2
  exit 1
fi

IFS= read -r -d '' PY <<'PYEOF' || true
import glob, ipaddress, json, os, re, shutil, socket, subprocess, sys, time, traceback

MAC = re.compile(r"(?<![0-9A-Fa-f])(?:[0-9A-Fa-f]{2}[:_-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])")
IPV4 = re.compile(r"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])")
IPV6_TOKEN = re.compile(r"(?<![0-9A-Za-z:.])[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[\w.-]+)?")
URL_CREDS = re.compile(r"(\w+://)[^\s/@]+@")
URL_QUERY = re.compile(r"(\w+://[^\s?#]+)[?#]\S*")
HOME = os.path.expanduser("~")
HOST = socket.gethostname()
KERNEL_HINT = re.compile(r"snd|sof|acp|hda|audio|blue|btusb|amdgpu|drm|segfault|oom|gamescope|steam", re.I)
LABEL = re.sub(r"[^A-Za-z0-9_-]", "", sys.argv[1]) if len(sys.argv) > 1 else ""
STAMP = time.strftime("%Y%m%d-%H%M%S") + ("-" + LABEL if LABEL else "")
LOG_PATH = os.path.expanduser("~/zs-inventory-%s.log" % STAMP)
DUMP_PATH = os.path.expanduser("~/zs-inventory-%s.pw-dump.json" % STAMP)
LOG = open(LOG_PATH, "w", buffering=1)
CONFIG_DIRS = ["/usr/share/wireplumber", "/etc/wireplumber", "~/.config/wireplumber",
               "/usr/share/pipewire", "/etc/pipewire", "~/.config/pipewire"]
CONFIG_HINT = re.compile(r"filter-graph|filter-chain|filter\.graph|node\.filter|audio\.mono|channelmix")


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


def run(cmd, timeout=30):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.TimeoutExpired) as e:
        return -1, "", str(e)


def lines_of(cmd):
    rc, so, se = run(cmd)
    text = [l.strip() for l in (so or se).strip().splitlines() if l.strip()]
    return " / ".join(text) if text else "n/a (rc=%d)" % rc


def block(title, cmd, tail=40, keep=None):
    rc, so, se = run(cmd)
    lines = (so or se).rstrip().splitlines()
    if keep is not None and so:
        lines = [l for l in lines if keep.search(l)]
    out("-- %s (rc=%d, %d lines%s)" % (" ".join(cmd) if title is None else title, rc, len(lines),
                                       ", last %d shown" % tail if len(lines) > tail else ""))
    for l in lines[-tail:]:
        out("  " + l)


def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return "n/a"


def compact(obj, limit=None):
    text = json.dumps(obj, separators=(",", ":"), sort_keys=True)
    return text if limit is None or len(text) <= limit else text[:limit] + "...(%d chars)" % len(text)


def props_of(o):
    return (o.get("info") or {}).get("props") or {}


def params_of(o):
    return (o.get("info") or {}).get("params") or {}


# ---------- sections ----------

def session():
    section("1. Session")
    out("Label: %s" % (LABEL or "-"))
    out("Time: " + time.strftime("%Y-%m-%d %H:%M:%S %z"))
    rel = dict(l.partition("=")[::2] for l in read("/etc/os-release").splitlines())
    out("OS: %s (VERSION_ID=%s BUILD_ID=%s VARIANT_ID=%s)" % tuple(
        rel.get(k, "?").strip('"') for k in ("PRETTY_NAME", "VERSION_ID", "BUILD_ID", "VARIANT_ID")))
    for f in ("sys_vendor", "product_name", "product_version", "board_name", "bios_version"):
        out("DMI %s: %s" % (f, read("/sys/class/dmi/id/" + f)))
    out("(product_name Jupiter = LCD Deck, Galileo = OLED Deck)")
    out("Kernel: " + lines_of(["uname", "-r"]))
    out("Uptime: %s s; boot id: %s" % (read("/proc/uptime").split()[0], read("/proc/sys/kernel/random/boot_id")))
    for k in ("XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "DESKTOP_SESSION", "WAYLAND_DISPLAY", "DISPLAY"):
        out("%s=%s" % (k, os.environ.get(k, "")))
    out("Over SSH: %s" % ("yes" if os.environ.get("SSH_CONNECTION") else "no"))
    out("Nested desktop dir present: %s" % os.path.isdir(os.path.join(os.environ["XDG_RUNTIME_DIR"], "nested_plasma")))
    counts = {}
    for comm in glob.glob("/proc/[0-9]*/comm"):
        name = read(comm)
        if re.match(r"(gamescope|steam|plasmashell|kwin_|startplasma|pipewire|wireplumber|bluetoothd)", name):
            counts[name] = counts.get(name, 0) + 1
    out("Running: " + (", ".join("%s x%d" % kv for kv in sorted(counts.items())) or "none of interest"))


def tools():
    section("2. Tools and versions")
    for tool in ("pw-cli", "pw-dump", "pw-metadata", "pw-play", "pactl", "paplay", "wpctl",
                 "journalctl", "coredumpctl", "systemctl", "bluetoothctl"):
        out("  %-12s %s" % (tool, shutil.which(tool) or "MISSING"))
    out("Python: " + sys.version.split()[0])
    out("PipeWire: " + lines_of(["pipewire", "--version"]))
    out("WirePlumber: " + lines_of(["wireplumber", "--version"]))
    out("pactl: " + lines_of(["pactl", "--version"]))
    out("User services: " + lines_of(["systemctl", "--user", "is-active", "pipewire", "wireplumber",
                                       "pipewire-pulse"]))


def support(objs):
    section("3. Filter-graph support")
    for d in ("/usr/lib/spa-0.2", "/usr/lib64/spa-0.2"):
        if not os.path.isdir(d):
            continue
        out("%s: %s" % (d, " ".join(sorted(os.listdir(d)))))
        for sub in ("filter-graph", "audioconvert"):
            path = os.path.join(d, sub)
            files = sorted(os.listdir(path)) if os.path.isdir(path) else []
            out("  %s/: %s" % (sub, ", ".join("%s (%d B)" % (f, os.path.getsize(os.path.join(path, f)))
                                               for f in files) or "MISSING"))
    mods = sorted(os.path.basename(p) for p in glob.glob("/usr/lib/pipewire-0.3/libpipewire-module-*.so"))
    out("PipeWire modules: %d; filter/loopback ones: %s" % (
        len(mods), ", ".join(m for m in mods if re.search(r"filter|loopback|echo", m)) or "none"))
    out("LV2 bundles: %s" % (", ".join(sorted(os.listdir("/usr/lib/lv2"))) if os.path.isdir("/usr/lib/lv2") else "none"))
    for o in objs:
        p = props_of(o)
        if o.get("type") == "PipeWire:Interface:Node" and p.get("media.class") == "Audio/Sink":
            names = [x.get("name") for x in params_of(o).get("PropInfo") or [] if isinstance(x, dict)]
            out("  %s: PropInfo offers audioconvert.filter-graph.N: %s"
                % (p.get("node.name"), "yes" if "audioconvert.filter-graph.N" in names else "NO"))


def defaults():
    section("4. Defaults and metadata")
    for l in run(["pactl", "info"])[1].splitlines():
        if re.match(r"(Server Name|Default Sink|Default Source|Default Sample|Default Channel)", l):
            out("  " + l.strip())
    block(None, ["pw-metadata", "0"])
    block(None, ["pw-metadata", "-n", "settings", "0"])


def nodes(objs, media_class):
    pa = {}
    try:
        pa = {p.get("name"): p for p in json.loads(run(["pactl", "-f", "json", "list", "sinks"])[1])}
    except ValueError:
        out("  (pactl -f json list sinks failed)")
    dname = run(["pactl", "get-default-sink"])[1].strip()
    for o in objs:
        p = props_of(o)
        if o.get("type") != "PipeWire:Interface:Node" or p.get("media.class") != media_class:
            continue
        info = o.get("info") or {}
        params = params_of(o)
        out("")
        out("%s id=%s serial=%s %s%s" % (media_class, o["id"], p.get("object.serial"), p.get("node.name"),
                                        "   <== DEFAULT" if p.get("node.name") == dname else ""))
        out("  state=%s" % info.get("state"))
        for k in sorted(p):
            out("  %s = %s" % (k, p[k]))
        pr = params.get("Props") or []
        out("  Props entries: %d" % len(pr))
        for i, e in enumerate(pr):
            out("  Props[%d]: %s" % (i, compact(e, None if i == 0 else 800)))
        names = [x.get("name") for x in params.get("PropInfo") or [] if isinstance(x, dict)]
        out("  PropInfo (%d): %s" % (len(names), ", ".join(str(n) for n in names)))
        for key in ("Format", "PortConfig", "Latency", "ProcessLatency"):
            if params.get(key):
                out("  %s: %s" % (key, compact(params[key], 600)))
        if p.get("node.name") in pa:
            s = pa[p.get("node.name")]
            out("  [pactl] active_port=%s ports=%s" % (s.get("active_port"), ", ".join(
                "%s (%s)" % (x.get("name"), x.get("availability")) for x in s.get("ports") or [])))


def devices(objs):
    section("6. Audio devices")
    for o in objs:
        p = props_of(o)
        if o.get("type") != "PipeWire:Interface:Device" or p.get("media.class") != "Audio/Device":
            continue
        params = params_of(o)
        out("")
        out("Device id=%s %s" % (o["id"], p.get("device.name")))
        for k in sorted(p):
            out("  %s = %s" % (k, p[k]))
        for e in params.get("EnumProfile") or []:
            out("  profile #%s %s (%s) available=%s priority=%s" % (
                e.get("index"), e.get("name"), e.get("description"), e.get("available"), e.get("priority")))
        for e in params.get("Profile") or []:
            out("  ACTIVE profile #%s %s" % (e.get("index"), e.get("name")))
        for e in params.get("EnumRoute") or []:
            out("  route #%s %s %s (%s) available=%s profiles=%s devices=%s" % (
                e.get("index"), e.get("direction"), e.get("name"), e.get("description"), e.get("available"),
                e.get("profiles"), e.get("devices")))
        for e in params.get("Route") or []:
            rp = e.get("props") or {}
            out("  ACTIVE route #%s %s %s device=%s volume=%s mute=%s channelVolumes=%s" % (
                e.get("index"), e.get("direction"), e.get("name"), e.get("device"),
                rp.get("volume"), rp.get("mute"), rp.get("channelVolumes")))


def graph(objs):
    section("7. Audio nodes and links")
    names = {}
    for o in objs:
        p = props_of(o)
        if o.get("type") == "PipeWire:Interface:Node" and re.search(r"Audio|Stream", str(p.get("media.class"))):
            names[o["id"]] = p.get("node.name") or p.get("application.name") or str(o["id"])
            out("  node %s %s [%s] state=%s%s" % (
                o["id"], names[o["id"]], p.get("media.class"), (o.get("info") or {}).get("state"),
                "".join(" %s=%s" % (k, p[k]) for k in ("target.object", "node.link-group", "node.virtual",
                                                        "factory.name") if k in p)))
    pairs = {}
    for o in objs:
        if o.get("type") == "PipeWire:Interface:Link":
            i = o.get("info") or {}
            key = (i.get("output-node-id"), i.get("input-node-id"))
            pairs[key] = pairs.get(key, 0) + 1
    for (a, b), n in sorted(pairs.items(), key=str):
        if a in names or b in names:
            out("  link %s -> %s (%d port links)" % (names.get(a, a), names.get(b, b), n))
    if not pairs:
        out("  no links (nothing playing)")


def config():
    section("8. WirePlumber settings and config files")
    block(None, ["wpctl", "settings"], tail=300)
    files, hints = [], []
    for d in CONFIG_DIRS:
        for root, _, fs in os.walk(os.path.expanduser(d)):
            for f in sorted(fs):
                path = os.path.join(root, f)
                files.append(path)
                try:
                    with open(path, errors="replace") as fh:
                        for n, line in enumerate(fh, 1):
                            t = line.strip()
                            if CONFIG_HINT.search(t) and not t.startswith("#"):
                                hints.append("%s:%d: %s" % (path, n, t[:160]))
                except OSError:
                    pass
    out("-- config files (%d)" % len(files))
    for f in files[:300]:
        out("  " + f)
    out("-- lines about filter graphs, filter chains, mono or channelmix (%d, first 120 shown)" % len(hints))
    for h in hints[:120]:
        out("  " + h)
    # WirePlumber's own filter-graph rules: the OLED speaker profile uses them on its sink.
    for path in ("/usr/share/wireplumber/scripts/node/filter-graph.lua",
                 "/usr/share/wireplumber/hardware-profiles/valve-galileo/wireplumber.conf.d/alsa-card1.conf"):
        text = read(path).splitlines()
        out("-- %s (%d lines, first 250 shown)" % (path, len(text)))
        for l in text[:250]:
            out("  " + l)


def crashes():
    section("9. Crash evidence")
    block(None, ["journalctl", "--list-boots", "--no-pager"], tail=4)
    rc, so, _ = run(["coredumpctl", "list", "--since", "-3d", "--no-pager"])
    block(None, ["coredumpctl", "list", "--since", "-3d", "--no-pager"], tail=30)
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
    for boot in ("-1", "0"):
        block(None, ["journalctl", "--user", "-b", boot, "--no-pager", "-o", "short-precise",
                     "-u", "pipewire", "-u", "wireplumber", "-u", "pipewire-pulse"], tail=150)
        block(None, ["journalctl", "--user", "-b", boot, "-p", "err", "--no-pager", "-o", "short-precise",
                     "-u", "pipewire*", "-u", "wireplumber*", "-u", "gamescope*", "-u", "steam*"], tail=60)
        block("kernel errors about audio, Bluetooth, GPU or crashes, boot %s" % boot,
              ["journalctl", "-k", "-b", boot, "-p", "err", "--no-pager", "-o", "short-precise"],
              tail=40, keep=KERNEL_HINT)


def earlier_runs():
    section("10. Earlier spike logs")
    logs = sorted(glob.glob(os.path.expanduser("~/zs-spike-*.log")), key=os.path.getmtime)
    for path in logs:
        out("  %s (%d B, %s)" % (path, os.path.getsize(path),
                                 time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(os.path.getmtime(path)))))
    if not logs:
        out("  none")
        return
    with open(logs[-1], errors="replace") as f:
        lines = f.read().splitlines()
    if len(lines) <= 400:
        out("-- newest: all %d lines" % len(lines))
        shown = lines
    else:
        out("-- newest: first 100 and last 300 of %d lines" % len(lines))
        shown = lines[:100] + ["..."] + lines[-300:]
    for l in shown:
        out("  " + l)


def main():
    out("Z's Utilities audio inventory, ticket 010. Read-only: changes nothing.")
    out("Log file: " + LOG_PATH)
    rc, so, se = run(["pw-dump"])
    try:
        objs = json.loads(so)
    except ValueError:
        objs = []
        out("WARNING: pw-dump failed (rc=%d): %s" % (rc, se.strip()[:200]))
    with open(DUMP_PATH, "w") as f:
        f.write(mask(so))
    steps = [session, tools, lambda: support(objs), defaults,
             lambda: (section("5a. Sinks"), nodes(objs, "Audio/Sink")),
             lambda: (section("5b. Sources"), nodes(objs, "Audio/Source")),
             lambda: devices(objs), lambda: graph(objs), config, crashes, earlier_runs]
    for step in steps:
        try:
            step()
        except Exception:
            out("  (this section failed)")
            out(traceback.format_exc())
    out("")
    out("Done. Read the log through before pasting it: Bluetooth and IP addresses, URL queries,")
    out("the hostname and the home path are masked, but journal lines can still name devices or networks.")
    out("Paste back %s." % LOG_PATH)
    out("Full PipeWire state: %s (%d B); send it only if asked." % (DUMP_PATH, len(so)))


try:
    main()
except KeyboardInterrupt:
    out("")
    out("Interrupted. Nothing was changed. Partial log: " + LOG_PATH)
PYEOF

exec python3 -I -c "$PY" "$@"
