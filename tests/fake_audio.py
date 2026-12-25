"""In-memory stand-ins for the audio system and the clocks, for driving the controller."""

import asyncio
import heapq
import itertools
from collections.abc import Mapping
from dataclasses import dataclass, field

from zs_utilities.audio_system import Sink, Snapshot
from zs_utilities.graph import Graph


@dataclass
class FakeSink:
    node_id: int
    serial: int
    name: str
    description: str
    channels: tuple[str, ...] = ("FL", "FR")
    hardware: bool = True
    is_hdmi: bool = False
    running: bool = True
    foreign: bool = False  # another app's graph sits on the node
    foreign_seen: bool = True  # False: it was loaded while idle, so read-back does not show it yet
    graph: dict[str, float] | None = None  # our graph's control values, as PipeWire holds them
    visible: bool = True  # PipeWire reports a graph loaded while suspended only once the node runs


class FakeAudioSystem:
    """Holds sinks and the graph on each. Records rule violations instead of crashing like 1.6.8."""

    def __init__(self) -> None:
        self._sinks: dict[str, FakeSink] = {}
        self._ids = itertools.count(40)
        self._serials = itertools.count(1000)
        self.default: str | None = None
        self.fail: Exception | None = None  # raised by every call while set
        self.violations: list[str] = []
        self.loads = 0
        self.events_closed = False
        self._events: asyncio.Queue[str] = asyncio.Queue()

    # --- test controls ---

    def add(self, name: str, **kw) -> FakeSink:
        s = FakeSink(node_id=next(self._ids), serial=next(self._serials), name=name,
                     description=kw.pop("description", name.title()), **kw)
        self._sinks[name] = s
        if self.default is None:
            self.default = name
        return s

    def sink(self, name: str) -> FakeSink:
        return self._sinks[name]

    def gains(self, name: str) -> tuple[float, float] | None:
        g = self._sinks[name].graph
        return None if g is None else (g["zsu_L_pre:Mult"], g["zsu_R_pre:Mult"])

    def bands(self, name: str) -> tuple[float, ...] | None:
        """The EQ gains on the left side, after checking the right side matches."""
        g = self._sinks[name].graph
        if g is None:
            return None
        left = tuple(g[f"zsu_L_b{n}:Gain"] for n in range(1, 9))
        assert left == tuple(g[f"zsu_R_b{n}:Gain"] for n in range(1, 9))
        return left

    def recreate(self, name: str) -> FakeSink:
        """The output comes back as a new node without our graph (resume, WirePlumber restart)."""
        old = self._sinks[name]
        s = FakeSink(node_id=next(self._ids), serial=next(self._serials), name=name,
                     description=old.description, channels=old.channels, hardware=old.hardware,
                     is_hdmi=old.is_hdmi, running=old.running)
        self._sinks[name] = s
        return s

    def unplug(self, name: str) -> None:
        del self._sinks[name]
        if self.default == name:
            self.default = next(iter(self._sinks), None)

    def set_running(self, name: str, running: bool) -> None:
        s = self._sinks[name]
        s.running = running
        if running:
            s.visible = True

    def push(self, line: str = "Event 'change' on sink #40") -> None:
        self._events.put_nowait(line)

    # --- AudioSystem ---

    async def snapshot(self) -> Snapshot:
        self._check()
        sinks = tuple(
            Sink(node_id=s.node_id, serial=s.serial, name=s.name, description=s.description,
                 channels=s.channels, hardware=s.hardware, is_hdmi=s.is_hdmi, running=s.running,
                 ours=dict(s.graph) if s.graph is not None and s.visible else None,
                 foreign=s.foreign and s.foreign_seen)
            for s in self._sinks.values())
        default = next((s for s in sinks if s.name == self.default), None)
        return Snapshot(sinks=sinks, default=default)

    async def load_graph(self, node_id: int, graph: Graph) -> None:
        self._check()
        s = self._by_id(node_id)
        if s.graph is not None:
            self.violations.append(f"replaced the graph on {s.name}")
        if not (s.hardware and s.channels == ("FL", "FR")):
            self.violations.append(f"loaded onto unsupported {s.name}")
        s.graph = graph.controls()
        s.visible = s.running
        self.loads += 1

    async def set_controls(self, node_id: int, controls: Mapping[str, float]) -> None:
        self._check()
        s = self._by_id(node_id)
        if s.graph is not None:  # PipeWire ignores controls of a graph that is not there
            s.graph.update(controls)

    async def remove_graph(self, node_id: int) -> None:
        self._check()
        s = self._by_id(node_id)
        if s.foreign:
            self.violations.append(f"removed a graph next to another on {s.name}")
        s.graph = None

    async def events(self):
        try:
            while True:
                yield await self._events.get()
        finally:
            self.events_closed = True

    def _check(self) -> None:
        if self.fail is not None:
            raise self.fail

    def _by_id(self, node_id: int) -> FakeSink:
        for s in self._sinks.values():
            if s.node_id == node_id:
                return s
        raise RuntimeError(f"no node {node_id}")


async def settle() -> None:
    """Let every ready task run until all are waiting."""
    for _ in range(50):
        await asyncio.sleep(0)


@dataclass
class FakeClock:
    now: float = 1000.0
    wall_start: float = 1_767_000_000.0
    asleep: float = 0.0  # time spent suspended: counts on the boot-time clock only
    _sleepers: list = field(default_factory=list)
    _seq: itertools.count = field(default_factory=itertools.count)

    def monotonic(self) -> float:
        return self.now

    def wall(self) -> float:
        return self.wall_start + self.now + self.asleep

    def boottime(self) -> float:
        return self.now + self.asleep

    def suspend(self, seconds: float) -> None:
        """Sleep the Deck: the monotonic clock and every timer on it stand still."""
        self.asleep += seconds

    async def sleep(self, seconds: float) -> None:
        fut = asyncio.get_running_loop().create_future()
        heapq.heappush(self._sleepers, (self.now + seconds, next(self._seq), fut))
        await fut

    async def advance(self, seconds: float) -> None:
        """Move time forward, waking each sleeper at its deadline in order."""
        target = self.now + seconds
        await settle()
        while self._sleepers and self._sleepers[0][0] <= target:
            deadline, _, fut = heapq.heappop(self._sleepers)
            self.now = max(self.now, deadline)
            if not fut.done():
                fut.set_result(None)
            await settle()
        self.now = target
        await settle()
