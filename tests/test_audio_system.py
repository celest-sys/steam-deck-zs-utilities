import asyncio
import json
import os

import pytest

from zs_utilities import audio_system
from zs_utilities.graph import Graph


def test_tools_run_against_the_users_pipewire(monkeypatch):
    monkeypatch.setenv("XDG_RUNTIME_DIR", "/somewhere/else")
    monkeypatch.setenv("LD_LIBRARY_PATH", "/loader/bundled/libs")
    monkeypatch.setenv("LC_ALL", "de_DE.UTF-8")

    out = asyncio.run(audio_system.run_tool(
        "sh", "-c",
        'printf "%s|%s|%s" "$XDG_RUNTIME_DIR" "${LD_LIBRARY_PATH-unset}" "$LC_ALL"'))

    assert out == f"/run/user/{os.getuid()}||C"


def test_a_failing_tool_reports_its_error():
    with pytest.raises(RuntimeError, match="Connection failure: Connection refused"):
        asyncio.run(audio_system.run_tool(
            "sh", "-c", "echo 'Connection failure: Connection refused' >&2; exit 1"))


PACTL_INFO = """\
Server String: /run/user/1000/pulse/native
Library Protocol Version: 35
Server Protocol Version: 35
Is Local: yes
Client Index: 66
Tile Size: 65472
User Name: deck
Host Name: steamdeck
Server Name: PulseAudio (on PipeWire 1.2.7)
Server Version: 15.0.0
Default Sample Specification: float32le 2ch 48000Hz
Default Channel Map: front-left,front-right
Default Sink: alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__hw_acp5x_1__sink
Default Source: alsa_input.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__hw_acp5x_0__source
Cookie: 4ab1:8e5c
"""


def test_server_name_comes_from_pactl_info(tmp_path, monkeypatch):
    (tmp_path / "info.txt").write_text(PACTL_INFO)
    pactl = tmp_path / "pactl"
    pactl.write_text(f'#!/bin/sh\n[ "$1" = info ] && exec cat "{tmp_path}/info.txt"\nexit 1\n')
    pactl.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}:{os.environ['PATH']}")

    assert asyncio.run(audio_system.server_name()) == "PulseAudio (on PipeWire 1.2.7)"


def test_a_hung_tool_times_out():
    with pytest.raises(RuntimeError, match="timed out"):
        asyncio.run(audio_system.run_tool("sleep", "5", timeout=0.2))


def test_a_missing_tool_reports_its_error():
    with pytest.raises(RuntimeError, match="zs-no-such-tool"):
        asyncio.run(audio_system.run_tool("zs-no-such-tool"))


# ---------- PipeWireAudio ----------
# Shapes follow pw-dump from PipeWire 1.6.8 on the Deck and 1.6.12 on the dev machine, trimmed.

SPEAKER = "alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Speaker__sink"
CONVERTER_PARAMS = ["channelmix.normalize", False, "audioconvert.filter-graph.disable", False,
                    "audioconvert.filter-graph", ""]


def _node(id, serial, props, state="suspended", props_entries=None):
    return {
        "id": id, "type": "PipeWire:Interface:Node",
        "info": {"state": state, "props": {"object.serial": serial, **props},
                 "params": {"Props": props_entries or []}},
    }


def _converter(channels):
    return {"volume": 1.0, "channelVolumes": [1.0] * len(channels), "channelMap": channels,
            "params": CONVERTER_PARAMS}


PW_DUMP = [
    {"id": 0, "type": "PipeWire:Interface:Core", "info": {"props": {"object.serial": 0}}},
    {"id": 33, "type": "PipeWire:Interface:Metadata", "props": {"metadata.name": "settings"},
     "metadata": [{"subject": 0, "key": "clock.rate", "type": "", "value": 48000}]},
    {"id": 42, "type": "PipeWire:Interface:Metadata", "props": {"metadata.name": "default"},
     "metadata": [
         {"subject": 0, "key": "default.audio.sink", "type": "Spa:String:JSON", "value": {"name": SPEAKER}},
         {"subject": 0, "key": "default.audio.source", "type": "Spa:String:JSON",
          "value": {"name": "alsa_input.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Mic1__source"}},
     ]},
    # The speaker, running, with our graph loaded: converter entry, ALSA follower entry, graph entry.
    _node(56, 1210, {
        "media.class": "Audio/Sink", "node.name": SPEAKER, "node.description": "Speakers",
        "device.api": "alsa", "api.alsa.path": "hw:acp5x,0", "device.profile.name": "HiFi: Speaker",
    }, state="running", props_entries=[
        _converter(["FL", "FR"]),
        {"cardName": "acp5x", "device": "hw:1", "latencyOffsetNsec": 0, "params": ["api.alsa.period-size", 1024]},
        {"params": ["zsu_L_pre:Control", 0.0, "zsu_L_pre:Mult", 0.5625, "zsu_L_pre:Add", 0.0,
                    "zsu_L_b1:Freq", 62.0, "zsu_L_b1:Gain", 0.0, "zsu_R_pre:Mult", 1.0]},
    ]),
    # Bluetooth headphones: two follower entries instead of one, no graph.
    _node(73, 1302, {
        "media.class": "Audio/Sink", "node.name": "bluez_output.00_00_00_00_00_00.1",
        "node.description": "Headphones", "device.api": "bluez5", "factory.name": "api.bluez5.a2dp.sink",
    }, props_entries=[_converter(["FL", "FR"]), {"latencyOffsetNsec": 0}, {"quality": 4}]),
    # An equalizer app's virtual sink.
    _node(80, 1400, {
        "media.class": "Audio/Sink", "node.name": "jamesdsp_sink", "node.description": "JamesDSP Sink",
        "node.virtual": True, "factory.name": "support.null-audio-sink",
    }, props_entries=[_converter(["FL", "FR"])]),
    # A mono sink, channels only in audio.position.
    _node(81, 1401, {
        "media.class": "Audio/Sink", "node.name": "mono_sink", "audio.position": "[ MONO ]",
        "device.api": "alsa",
    }),
    # HDMI with another program's graph on it.
    _node(90, 1500, {
        "media.class": "Audio/Sink", "node.name": "alsa_output.pci-0000_04_00.1.hdmi-stereo-extra2",
        "node.description": "HDMI 2", "device.api": "alsa", "api.alsa.path": "hdmi:0,2",
    }, state="idle", props_entries=[
        _converter(["FL", "FR"]),
        {"params": ["valve_deck_speakers:Gain", 0.0]},
    ]),
    # Not sinks.
    _node(60, 1220, {"media.class": "Audio/Source", "node.name": "mic"}),
    _node(61, 1221, {"media.class": "Stream/Output/Audio", "node.name": "Firefox"}, state="running"),
]


def _fake_tool(tmp_path, monkeypatch, name, script):
    tool = tmp_path / name
    tool.write_text("#!/bin/sh\n" + script)
    tool.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}:{os.environ['PATH']}")


def _snapshot_of(tmp_path, monkeypatch, dump: bytes):
    (tmp_path / "dump.json").write_bytes(dump)
    _fake_tool(tmp_path, monkeypatch, "pw-dump", f'exec cat "{tmp_path}/dump.json"\n')
    return asyncio.run(audio_system.PipeWireAudio().snapshot())


def test_snapshot_reads_each_sink_and_the_default(tmp_path, monkeypatch):
    snap = _snapshot_of(tmp_path, monkeypatch, json.dumps(PW_DUMP).encode())

    sinks = {s.node_id: s for s in snap.sinks}
    assert sorted(sinks) == [56, 73, 80, 81, 90]
    assert snap.default == sinks[56]

    speaker = sinks[56]
    assert (speaker.serial, speaker.name, speaker.description) == (1210, SPEAKER, "Speakers")
    assert speaker.channels == ("FL", "FR")
    assert speaker.hardware and speaker.running and not speaker.is_hdmi and not speaker.foreign
    assert speaker.ours == {"zsu_L_pre:Control": 0.0, "zsu_L_pre:Mult": 0.5625, "zsu_L_pre:Add": 0.0,
                            "zsu_L_b1:Freq": 62.0, "zsu_L_b1:Gain": 0.0, "zsu_R_pre:Mult": 1.0}

    bluetooth = sinks[73]
    assert bluetooth.hardware and not bluetooth.running
    assert bluetooth.channels == ("FL", "FR") and bluetooth.ours is None and not bluetooth.foreign

    assert not sinks[80].hardware  # virtual
    assert sinks[81].channels == ("MONO",)
    assert sinks[81].description == "mono_sink"  # falls back to the node name

    hdmi = sinks[90]
    assert hdmi.is_hdmi and hdmi.foreign and hdmi.ours is None and not hdmi.running


def test_a_virtual_sink_is_not_hardware_even_with_a_device_api(tmp_path, monkeypatch):
    sink = _node(80, 1400, {"media.class": "Audio/Sink", "node.name": "virtual_sink",
                            "device.api": "alsa", "node.virtual": True})

    snap = _snapshot_of(tmp_path, monkeypatch, json.dumps([sink]).encode())

    assert not snap.sinks[0].hardware


def test_snapshot_without_a_default_output(tmp_path, monkeypatch):
    dump = [o for o in PW_DUMP if o["id"] != 42]

    assert _snapshot_of(tmp_path, monkeypatch, json.dumps(dump).encode()).default is None


def test_snapshot_survives_bytes_that_are_not_utf8(tmp_path, monkeypatch):
    dump = json.dumps(PW_DUMP).encode().replace(b'"Speakers"', b'"Speak\xb8ers"')

    snap = _snapshot_of(tmp_path, monkeypatch, dump)

    assert snap.default is not None and snap.default.description == "Speak\ufffders"


def test_a_broken_pw_dump_raises_instead_of_reporting_no_sinks(tmp_path, monkeypatch):
    with pytest.raises(RuntimeError, match="pw-dump"):
        _snapshot_of(tmp_path, monkeypatch, b'[{"id": 0, "type": ')


def _recording_pw_cli(tmp_path, monkeypatch, extra=""):
    _fake_tool(tmp_path, monkeypatch, "pw-cli", f'printf "%s\\0" "$@" > "{tmp_path}/args"\n{extra}')
    return lambda: (tmp_path / "args").read_bytes().decode().split("\0")[:-1]


def test_load_graph_sets_the_plugins_order(tmp_path, monkeypatch):
    args = _recording_pw_cli(tmp_path, monkeypatch)

    asyncio.run(audio_system.PipeWireAudio().load_graph(56, Graph(left=0.5625, right=1.0)))

    verb, node, param, body = args()
    assert (verb, node, param) == ("set-param", "56", "Props")
    head, tail = '{ params = [ "audioconvert.filter-graph.9001" ', " ] }"
    assert body.startswith(head) and body.endswith(tail)
    assert json.loads(body[len(head):-len(tail)]) == Graph(left=0.5625, right=1.0).text()


def test_set_controls_updates_values_in_place(tmp_path, monkeypatch):
    args = _recording_pw_cli(tmp_path, monkeypatch)

    asyncio.run(audio_system.PipeWireAudio().set_controls(56, {"zsu_L_pre:Mult": 0.25, "zsu_R_b3:Gain": -6}))

    assert args() == ["set-param", "56", "Props", '{ params = [ "zsu_L_pre:Mult" 0.25 "zsu_R_b3:Gain" -6.0 ] }']


def test_remove_graph_clears_the_plugins_order(tmp_path, monkeypatch):
    args = _recording_pw_cli(tmp_path, monkeypatch)

    asyncio.run(audio_system.PipeWireAudio().remove_graph(56))

    assert args() == ["set-param", "56", "Props", '{ params = [ "audioconvert.filter-graph.9001" "" ] }']


def test_a_pw_cli_error_raises_even_with_exit_code_0(tmp_path, monkeypatch):
    # pw-cli 1.6 reports an unknown node on stderr and still exits 0.
    _recording_pw_cli(tmp_path, monkeypatch, extra="echo 'Error: \"set-param: unknown global 99999\"' >&2\n")

    with pytest.raises(RuntimeError, match="unknown global 99999"):
        asyncio.run(audio_system.PipeWireAudio().set_controls(99999, {"zsu_L_pre:Mult": 1.0}))


SUBSCRIBE_LINES = """\
Event 'new' on sink-input #60
Event 'change' on sink #1210
Event 'change' on client #66
Event 'change' on server #4294967295
Event 'new' on card #3
Event 'remove' on sink #1210
"""


def _fake_subscribe(tmp_path, body):
    tool = tmp_path / "pactl"
    tool.write_text("#!/bin/sh\n" + body)
    tool.chmod(0o755)
    return (str(tool), "subscribe")


async def _take(events, n):
    out = []
    async for item in events:
        out.append(item)
        if len(out) == n:
            break
    return out


class _Sleeps:
    """Records backoff sleeps without waiting; stops the stream after `limit` of them."""

    def __init__(self, limit=100):
        self.delays, self.limit = [], limit

    async def __call__(self, delay):
        self.delays.append(delay)
        if len(self.delays) >= self.limit:
            raise _Stop


class _Stop(Exception):
    pass


def test_events_pass_on_sink_and_server_changes_only(tmp_path):
    (tmp_path / "lines").write_text(SUBSCRIBE_LINES)
    cmd = _fake_subscribe(tmp_path, f'cat "{tmp_path}/lines"\nexec sleep 30\n')

    async def run():
        events = audio_system.PipeWireAudio(subscribe=cmd).events()
        try:
            return await _take(events, 3)
        finally:
            await events.aclose()

    assert asyncio.run(run()) == [
        "Event 'change' on sink #1210",
        "Event 'change' on server #4294967295",
        "Event 'remove' on sink #1210",
    ]


def test_events_restart_with_growing_backoff_and_say_so(tmp_path):
    cmd = _fake_subscribe(tmp_path, "echo \"Event 'change' on sink #7\"\n")  # exits at once
    sleeps = _Sleeps()

    async def run():
        events = audio_system.PipeWireAudio(subscribe=cmd, sleep=sleeps, clock=lambda: 0.0).events()
        try:
            return await _take(events, 5)
        finally:
            await events.aclose()

    sink = "Event 'change' on sink #7"
    assert asyncio.run(run()) == [sink, "restarted", sink, "restarted", sink]
    assert sleeps.delays == [1.0, 2.0]


def test_backoff_resets_after_a_long_run(tmp_path):
    cmd = _fake_subscribe(tmp_path, "echo \"Event 'change' on sink #7\"\n")
    sleeps = _Sleeps()
    ticks = iter(range(0, 10_000, 31))  # every run seems to last 31 s

    async def run():
        events = audio_system.PipeWireAudio(subscribe=cmd, sleep=sleeps, clock=lambda: next(ticks)).events()
        try:
            await _take(events, 7)
        finally:
            await events.aclose()

    asyncio.run(run())
    assert sleeps.delays == [1.0, 1.0, 1.0]


def test_a_child_that_cannot_start_is_retried_up_to_30_s_apart(tmp_path):
    sleeps = _Sleeps(limit=7)

    async def run():
        events = audio_system.PipeWireAudio(subscribe=(str(tmp_path / "missing"),), sleep=sleeps).events()
        await _take(events, 1)

    with pytest.raises(_Stop):
        asyncio.run(run())
    assert sleeps.delays == [1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 30.0]


def _gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def test_closing_the_events_kills_the_child(tmp_path):
    cmd = _fake_subscribe(tmp_path, f'echo $$ > "{tmp_path}/pid"\necho "Event \'change\' on sink #7"\nexec sleep 30\n')

    async def run():
        events = audio_system.PipeWireAudio(subscribe=cmd).events()
        await _take(events, 1)
        pid = int((tmp_path / "pid").read_text())
        assert not _gone(pid)
        await events.aclose()
        assert _gone(pid)

    asyncio.run(run())


def test_cancelling_the_reader_kills_the_child(tmp_path):
    cmd = _fake_subscribe(tmp_path, f'echo $$ > "{tmp_path}/pid"\necho "Event \'change\' on sink #7"\nexec sleep 30\n')

    async def run():
        seen = asyncio.Event()

        async def reader():
            async for _ in audio_system.PipeWireAudio(subscribe=cmd).events():
                seen.set()

        task = asyncio.create_task(reader())
        await seen.wait()
        pid = int((tmp_path / "pid").read_text())
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert _gone(pid)

    asyncio.run(run())
