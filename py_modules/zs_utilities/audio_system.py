"""The plugin's only gateway to the user's audio system (pactl, pw-cli, pw-dump)."""

import asyncio
import json
import os
import re
import time
from collections.abc import AsyncGenerator, AsyncIterator, Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass
from typing import Any, Protocol

from .graph import PREFIX, Graph
from .hdmi import is_hdmi


def _tool_env() -> dict[str, str]:
    # Decky starts plugins without XDG_RUNTIME_DIR, which the tools need to find
    # the user's PipeWire socket. An empty LD_LIBRARY_PATH stops the loader's
    # bundled libraries from leaking into system tools. The C locale keeps the
    # tools' text output in English, which the parsers here expect.
    env = dict(os.environ)
    env["XDG_RUNTIME_DIR"] = f"/run/user/{os.getuid()}"
    env["LD_LIBRARY_PATH"] = ""
    env["LC_ALL"] = "C"
    return env


async def run_tool(*args: str, timeout: float = 10.0, error_marker: str | None = None) -> str:
    """Run an audio tool as this user against their PipeWire and return its stdout.

    Raises RuntimeError when the tool is missing, fails or runs past `timeout` seconds.
    Some tools (pw-cli) exit 0 after an error: with `error_marker`, any line of stdout or
    stderr that contains it also counts as a failure.
    """
    try:
        proc = await asyncio.create_subprocess_exec(
            *args,
            env=_tool_env(),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as e:
        raise RuntimeError(f"{args[0]} failed: {e}") from e
    try:
        stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        raise RuntimeError(f"{args[0]} timed out after {timeout:g} s") from None
    if proc.returncode != 0:
        detail = stderr.decode(errors="replace").strip() or f"exit code {proc.returncode}"
        raise RuntimeError(f"{args[0]} failed: {detail}")
    out = stdout.decode(errors="replace")
    if error_marker:
        lines = (out + "\n" + stderr.decode(errors="replace")).splitlines()
        bad = [line.strip() for line in lines if error_marker in line]
        if bad:
            raise RuntimeError(f"{args[0]} failed: {' | '.join(bad)}")
    return out


async def server_name() -> str:
    """Return the sound server's name as `pactl info` reports it."""
    for line in (await run_tool("pactl", "info")).splitlines():
        key, _, value = line.partition(":")
        if key == "Server Name":
            return value.strip()
    raise RuntimeError("pactl info reported no server name")


@dataclass(frozen=True)
class Sink:
    node_id: int  # for pw-cli; PipeWire reuses ids after a node goes away
    serial: int  # object.serial, never reused: tells a recreated output apart
    name: str  # node.name
    description: str  # node.description
    channels: tuple[str, ...]  # e.g. ("FL", "FR")
    hardware: bool  # device.api set and not node.virtual
    is_hdmi: bool
    running: bool  # read-back is complete only while the node runs
    ours: Mapping[str, float] | None  # our graph's `node:port` values as read back; None if none seen
    foreign: bool  # read-back shows another graph's controls on this node


@dataclass(frozen=True)
class Snapshot:
    sinks: tuple[Sink, ...]
    default: Sink | None


class AudioSystem(Protocol):
    async def snapshot(self) -> Snapshot: ...

    async def load_graph(self, node_id: int, graph: Graph) -> None:
        """Load our graph into the plugin's order, which must be empty."""
        ...

    async def set_controls(self, node_id: int, controls: Mapping[str, float]) -> None:
        """Change our graph's control values in place."""
        ...

    async def remove_graph(self, node_id: int) -> None:
        """Clear the plugin's order. Only safe when ours is the only graph on the node."""
        ...

    def events(self) -> AsyncIterator[str]:
        """One item per sink or default-output change, until the iterator is closed."""
        ...


# A higher order runs first. Nothing on the LCD Deck uses this one; WirePlumber's own graph
# rules count up from 0.
ORDER = 9001
_PARAM = f"audioconvert.filter-graph.{ORDER}"

# pactl subscribe lines that can change which output plays or what sits on it. A server
# change is a new default output. Sink-input and client events do not count.
_EVENT = re.compile(r"^Event '(?:new|change|remove)' on (?:sink|server) #")
_BACKOFF_MAX = 30.0


class PipeWireAudio:
    """The real audio system: pw-dump to read, pw-cli to change, pactl subscribe to watch."""

    def __init__(
        self,
        subscribe: Sequence[str] = ("pactl", "subscribe"),
        sleep: Callable[[float], Awaitable[Any]] = asyncio.sleep,
        clock: Callable[[], float] = time.monotonic,
    ):
        self._subscribe = tuple(subscribe)
        self._sleep = sleep
        self._clock = clock

    async def snapshot(self) -> Snapshot:
        text = await run_tool("pw-dump")
        try:
            objs = json.loads(text)
        except ValueError as e:
            raise RuntimeError(f"pw-dump returned no valid JSON: {e}") from None
        if not isinstance(objs, list):
            raise RuntimeError("pw-dump returned no object list")
        sinks = tuple(s for s in map(_sink, objs) if s is not None)
        name = _default_sink_name(objs)
        return Snapshot(sinks, next((s for s in sinks if s.name == name), None))

    async def load_graph(self, node_id: int, graph: Graph) -> None:
        await self._set_props(node_id, f'{{ params = [ "{_PARAM}" {json.dumps(graph.text())} ] }}')

    async def set_controls(self, node_id: int, controls: Mapping[str, float]) -> None:
        pairs = " ".join(f'"{k}" {float(v)!r}' for k, v in controls.items())
        await self._set_props(node_id, f"{{ params = [ {pairs} ] }}")

    async def remove_graph(self, node_id: int) -> None:
        await self._set_props(node_id, f'{{ params = [ "{_PARAM}" "" ] }}')

    async def _set_props(self, node_id: int, body: str) -> None:
        await run_tool("pw-cli", "set-param", str(node_id), "Props", body, error_marker="rror")

    async def events(self) -> AsyncGenerator[str, None]:
        """Relevant `pactl subscribe` lines. The child restarts with backoff whenever it exits,
        and each restart yields "restarted", since events may have been missed meanwhile."""
        delay = 1.0
        started_before = False
        while True:
            proc = None
            try:
                try:
                    proc = await asyncio.create_subprocess_exec(
                        *self._subscribe,
                        env=_tool_env(),
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.DEVNULL,
                    )
                except OSError:
                    pass
                else:
                    start = self._clock()
                    if started_before:
                        yield "restarted"
                    started_before = True
                    assert proc.stdout is not None
                    while line := await proc.stdout.readline():
                        text = line.decode(errors="replace").strip()
                        if _EVENT.match(text):
                            yield text
                    await proc.wait()
                    if self._clock() - start >= _BACKOFF_MAX:
                        delay = 1.0
            finally:
                if proc is not None and proc.returncode is None:
                    proc.kill()
                    await proc.wait()
            await self._sleep(delay)
            delay = min(delay * 2, _BACKOFF_MAX)


def _sink(obj: Any) -> Sink | None:
    info = obj.get("info") or {}
    props = info.get("props") or {}
    if obj.get("type") != "PipeWire:Interface:Node" or props.get("media.class") != "Audio/Sink":
        return None
    entries = (info.get("params") or {}).get("Props") or []
    channels = next((e["channelMap"] for e in entries if e.get("channelMap")), None)
    if not channels:
        channels = re.findall(r"[A-Z0-9]+", str(props.get("audio.position", "")))
    # Props[0] is the converter's own entry; each loaded graph adds one with `node:port` values.
    values: dict[str, Any] = {}
    for e in entries:
        p = e.get("params") or []
        values.update({p[i]: p[i + 1] for i in range(0, len(p) - 1, 2) if isinstance(p[i], str)})
    ours = {k: float(v) for k, v in values.items()
            if k.startswith(PREFIX) and isinstance(v, (int, float)) and not isinstance(v, bool)}
    name = str(props.get("node.name", ""))
    return Sink(
        node_id=obj["id"],
        serial=int(props["object.serial"]),
        name=name,
        description=str(props.get("node.description") or name),
        channels=tuple(channels),
        hardware=bool(props.get("device.api")) and props.get("node.virtual") not in (True, "true"),
        is_hdmi=is_hdmi(props),
        running=info.get("state") == "running",
        ours=ours or None,
        foreign=any(":" in k and not k.startswith(PREFIX) for k in values),
    )


def _default_sink_name(objs: list[Any]) -> str | None:
    for obj in objs:
        if (obj.get("type") != "PipeWire:Interface:Metadata"
                or (obj.get("props") or {}).get("metadata.name") != "default"):
            continue
        for entry in obj.get("metadata") or []:
            value = entry.get("value")
            if entry.get("key") == "default.audio.sink" and isinstance(value, dict):
                return value.get("name")
    return None
