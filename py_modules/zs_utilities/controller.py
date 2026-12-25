"""Keeps the audio system in line with the wanted balance.

Rules from testing on PipeWire 1.6.8, which can corrupt its heap or crash otherwise:
- one graph per stereo hardware output, loaded once into an empty order;
- every later change is an in-place control update, never a replace;
- read-back is complete only while the node runs, so a node that does not run and shows no
  graph of ours is left alone until it does;
- a graph is removed only on unload, and only where it is the only graph on the node.
"""

import asyncio
import contextlib
import logging
import math
import time
from collections.abc import Awaitable, Callable, Mapping
from typing import Any, Protocol

from .audio_system import AudioSystem, Sink, Snapshot
from .graph import Graph, balance_gains
from .settings import Settings

STEREO = ("FL", "FR")
NEUTRAL = Graph()
DEBOUNCE = 0.25  # seconds: one check per burst of audio events
SAFETY_CHECK = 30.0  # seconds between checks that catch what events miss
# A graph loaded on a running node may take a moment to show in read-back (about 15 ms in
# testing). Within this window a missing graph counts as still settling, never as lost, so a
# slow read-back cannot make the controller load it twice. Read-back does not show orders, so
# there is no direct way to check that the order is empty.
LOAD_SETTLE = 10.0


class Clock(Protocol):
    def monotonic(self) -> float: ...

    def wall(self) -> float: ...

    async def sleep(self, seconds: float) -> None: ...


class SystemClock:
    def monotonic(self) -> float:
        return time.monotonic()

    def wall(self) -> float:
        return time.time()

    async def sleep(self, seconds: float) -> None:
        await asyncio.sleep(seconds)


def _same(a: float | None, b: float) -> bool:
    return a is not None and math.isclose(a, b, abs_tol=1e-4)


def _supported(sink: Sink) -> bool:
    return sink.hardware and tuple(sink.channels) == STEREO


class Controller:
    def __init__(self, audio: AudioSystem, settings: Settings, *,
                 emit: Callable[[dict[str, Any]], Awaitable[None]],
                 log: logging.Logger, clock: Clock | None = None):
        self._audio = audio
        self._settings = settings
        self._emit = emit
        self._log = log
        self._clock = clock or SystemClock()
        self._lock = asyncio.Lock()
        self._balance = _clamp(settings.get("balance", 0))
        self._auto = settings.get("autoCorrect", True) is not False
        self._written: dict[int, dict[str, float]] = {}  # by serial: values we last set
        self._loaded_at: dict[int, float] = {}  # by serial: monotonic time of our load
        self._requested: set[int] = set()  # serials the user asked to apply to while they were idle
        self._status = "Not applied"
        self._reapplied_at: float | None = None  # wall time of the last automatic fix
        self._last_emitted: dict[str, Any] | None = None
        self._default_serial: int | None = None
        self._dirty = asyncio.Event()
        self._tasks: list[asyncio.Task] = []

    # --- calls from the panel and the plugin ---

    def state(self) -> dict[str, Any]:
        return {"balance": self._balance, "autoCorrect": self._auto,
                "status": self._status, "reappliedAt": self._reapplied_at}

    async def start(self) -> None:
        self._log.info("Balance %d, auto-correct %s, from settings",
                       self._balance, "on" if self._auto else "off")
        await self._reconcile(user=True)
        self._tasks = [asyncio.create_task(t()) for t in (self._watch, self._debounce, self._safety)]

    async def set_balance(self, value: int) -> dict[str, Any]:
        self._balance = _clamp(value)
        self._save("balance", self._balance)
        await self._reconcile(user=True)
        return self.state()

    async def set_auto_correct(self, on: bool) -> dict[str, Any]:
        self._auto = bool(on)
        self._save("autoCorrect", self._auto)
        self._log.info("Auto-correct %s", "on" if self._auto else "off")
        await self._reconcile(user=self._auto)
        return self.state()

    async def force_apply(self) -> dict[str, Any]:
        await self._reconcile(user=True, force=True)
        return self.state()

    async def stop(self) -> None:
        """Stop watching, then take our graph off every output: remove it where it is alone,
        else make it neutral."""
        for task in self._tasks:
            task.cancel()
        for task in self._tasks:
            with contextlib.suppress(asyncio.CancelledError):
                await task
        self._tasks = []
        async with self._lock:
            try:
                snap = await self._audio.snapshot()
            except Exception as e:
                self._log.error("Cannot clear the balance on unload: %s", e)
                return
            for sink in snap.sinks:
                if sink.ours is None and sink.serial not in self._written:
                    continue
                try:
                    if sink.foreign or not sink.running:
                        # An idle node may hold another graph that read-back does not show yet.
                        await self._audio.set_controls(sink.node_id, NEUTRAL.controls())
                        self._log.info("Unload: set neutral on %s (%s)", sink.name,
                                       "it holds another graph" if sink.foreign else "it is idle")
                    else:
                        await self._audio.remove_graph(sink.node_id)
                        self._log.info("Unload: removed the graph from %s", sink.name)
                except Exception as e:
                    self._log.error("Unload: cannot clear %s: %s", sink.name, e)
            self._written.clear()

    # --- watching ---

    async def _watch(self) -> None:
        async for _ in self._audio.events():
            self._dirty.set()

    async def _debounce(self) -> None:
        while True:
            await self._dirty.wait()
            await self._clock.sleep(DEBOUNCE)
            self._dirty.clear()
            await self._reconcile(user=False)

    async def _safety(self) -> None:
        while True:
            await self._clock.sleep(SAFETY_CHECK)
            await self._reconcile(user=False)

    # --- reconcile ---

    def _graph(self) -> Graph:
        left, right = balance_gains(self._balance)
        return Graph(left=left, right=right)

    async def _reconcile(self, *, user: bool, force: bool = False) -> None:
        """Compare the wanted and actual state and fix the difference. Never raises."""
        async with self._lock:
            try:
                snap = await self._audio.snapshot()
                status = await self._apply(snap, user=user, force=force)
            except Exception as e:
                status = f"Error: {e}"
                if status != self._status:
                    self._log.error("Applying the balance failed: %s", e)
            self._status = status
            try:
                await self._publish()
            except Exception as e:
                self._log.error("Cannot send the state to the panel: %s", e)

    async def _apply(self, snap: Snapshot, *, user: bool, force: bool) -> str:
        sink = snap.default
        want = self._graph().controls()
        if user or self._auto:  # outputs that already hold our graph keep the same balance
            for other in snap.sinks:
                if other is not sink and other.ours is not None and _supported(other):
                    try:
                        await self._ensure(other, want, fix=True, force=False)
                    except Exception as e:
                        self._log.error("Cannot update %s: %s", other.name, e)
        if sink is None:
            self._note_default(None, "no output")
            return "No output"
        self._note_default(sink, f"channels {','.join(sink.channels)}, "
                                 f"{'hardware' if sink.hardware else 'virtual'}")
        if not _supported(sink):
            return "Unsupported output"
        fix = user or self._auto or sink.serial in self._requested
        outcome, wrote = await self._ensure(sink, want, fix=fix, force=force)
        if outcome == "waiting" and user:
            self._requested.add(sink.serial)
        if wrote and not user:
            self._reapplied_at = self._clock.wall()
        return {
            "active": f"Active on {sink.description}",
            "waiting": f"Waiting for audio on {sink.description}",
            "not_applied": "Not applied",
        }[outcome]

    async def _ensure(self, sink: Sink, want: Mapping[str, float], *,
                      fix: bool, force: bool) -> tuple[str, bool]:
        """Bring one output's graph to `want`. Returns the outcome and whether it wrote."""
        serial = sink.serial
        settling = self._clock.monotonic() - self._loaded_at.get(serial, -math.inf) < LOAD_SETTLE
        if sink.ours is not None or (serial in self._written and (not sink.running or settling)):
            have = sink.ours if sink.ours is not None else self._written[serial]
            diff = {k: v for k, v in want.items() if force or not _same(have.get(k), v)}
            if diff and not fix:
                return "not_applied", False
            if diff:
                await self._audio.set_controls(sink.node_id, diff)
                self._log.info("Set %s on %s", _describe(want), sink.name)
            self._written[serial] = dict(want)
            return "active", bool(diff)
        if serial in self._written:
            self._log.warning("Balance graph lost on %s", sink.name)
            del self._written[serial]
        if not fix:
            return "not_applied", False
        if not sink.running:
            return "waiting", False
        await self._audio.load_graph(sink.node_id, self._graph())
        self._written[serial] = dict(want)
        self._loaded_at[serial] = self._clock.monotonic()
        self._requested.discard(serial)
        self._log.info("Loaded the balance graph on %s with %s", sink.name, _describe(want))
        return "active", True

    def _save(self, key: str, value: Any) -> None:
        try:
            self._settings.set(key, value)
        except OSError as e:
            self._log.error("Cannot save %s: %s", key, e)

    def _note_default(self, sink: Sink | None, detail: str) -> None:
        serial = sink.serial if sink else None
        if serial != self._default_serial:
            self._default_serial = serial
            self._log.info("Default output: %s (%s)", sink.name if sink else "none", detail)

    async def _publish(self) -> None:
        state = self.state()
        if state != self._last_emitted:
            self._last_emitted = state
            await self._emit(state)


def _clamp(value: Any) -> int:
    try:
        return max(-100, min(100, int(value)))
    except (TypeError, ValueError):
        return 0


def _describe(controls: Mapping[str, float]) -> str:
    return "L %.4f R %.4f" % (controls["zsu_L_pre:Mult"], controls["zsu_R_pre:Mult"])
