"""Keeps the audio system in line with the wanted balance and EQ.

The balance applies to every stereo hardware output, the EQ only to HDMI/DisplayPort ones.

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
from .graph import BANDS, FLAT, Graph, balance_gains
from .settings import Settings

STEREO = ("FL", "FR")
NEUTRAL = Graph()
DEBOUNCE = 0.25  # seconds: one check per burst of audio events
SAFETY_CHECK = 30.0  # seconds between checks that catch what events miss
HDMI_RESET_DELAY = 10.0  # seconds after HDMI goes away before an unplug resets the EQ
SUSPEND_MIN = 1.0  # seconds of boot-time gain over monotonic time that prove a suspend
# A graph loaded on a running node may take a moment to show in read-back (about 15 ms in
# testing). Within this window a missing graph counts as still settling, never as lost, so a
# slow read-back cannot make the controller load it twice. Read-back does not show orders, so
# there is no direct way to check that the order is empty.
LOAD_SETTLE = 10.0


class Clock(Protocol):
    def monotonic(self) -> float: ...

    def boottime(self) -> float:
        """Like monotonic, but keeps counting while the Deck is suspended."""
        ...

    def wall(self) -> float: ...

    async def sleep(self, seconds: float) -> None: ...


class SystemClock:
    def monotonic(self) -> float:
        return time.monotonic()

    def boottime(self) -> float:
        return time.clock_gettime(time.CLOCK_BOOTTIME)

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
                 log: logging.Logger, clock: Clock | None = None, boot_id: str = ""):
        self._audio = audio
        self._settings = settings
        self._emit = emit
        self._log = log
        self._clock = clock or SystemClock()
        self._lock = asyncio.Lock()
        self._balance = _clamp(settings.get("balance", 0))
        self._auto = settings.get("autoCorrect", True) is not False
        self._bands: tuple[float, ...] = FLAT  # EQ gains in dB
        self._selected: str | None = "Flat"  # None while the sliders differ from any preset
        self._based_on: str | None = None  # the saved preset the sliders started from; Save overwrites it
        self._eq_on = True  # off plays the bands flat, to compare before and after
        self._presets: dict[str, tuple[float, ...]] = _load_presets(settings.get("eqPresets"))
        self._boot_id = boot_id
        self._restore_eq(settings.get("eqActive"))
        self._hdmi_seen_gap: float | None = None  # sleep-clock gap when HDMI was last seen
        self._reset_timer: asyncio.Task | None = None
        self._hdmi: str | None = None  # description of a connected HDMI output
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
                "status": self._status, "reappliedAt": self._reapplied_at,
                "eq": {"bands": list(self._bands), "selected": self._selected,
                       "basedOn": self._based_on, "presets": sorted(self._presets, key=str.casefold),
                       "enabled": self._eq_on,
                       "preampDb": Graph(bands=self._bands).preamp_db, "hdmi": self._hdmi}}

    async def start(self) -> None:
        self._log.info("Balance %d, auto-correct %s, from settings",
                       self._balance, "on" if self._auto else "off")
        if self._bands != FLAT:
            self._log.info("EQ restored: %s", _describe(Graph(bands=self._bands)))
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

    async def eq_set_band(self, index: int, db: float) -> dict[str, Any]:
        if not 0 <= int(index) < len(BANDS):
            raise ValueError(f"no EQ band {index}")
        bands = list(self._bands)
        bands[int(index)] = max(-12.0, min(12.0, round(float(db) * 2) / 2))
        self._bands = tuple(bands)
        self._selected = None
        self._eq_on = True
        self._cancel_reset()
        self._save_eq()
        await self._reconcile(user=True)
        return self.state()

    async def eq_select(self, name: str) -> dict[str, Any]:
        if name == "Flat":
            self._bands, self._based_on = FLAT, None
        elif name in self._presets:
            self._bands, self._based_on = self._presets[name], name
        else:
            return self._answer(f"No preset named {name}")
        self._selected = name
        self._eq_on = True
        self._cancel_reset()
        self._save_eq()
        await self._reconcile(user=True)
        return self._answer(None)

    async def eq_set_enabled(self, on: bool) -> dict[str, Any]:
        self._eq_on = bool(on)
        self._log.info("EQ %s", "on" if self._eq_on else "off")
        self._save_eq()
        await self._reconcile(user=True)
        return self.state()

    async def eq_save(self) -> dict[str, Any]:
        """Overwrite the preset the sliders came from. Flat and new tunings need Save as."""
        name = self._based_on
        if name is None or name not in self._presets:
            return self._answer("Enter a name for the preset")
        self._store_preset(name)
        return self._answer(None)

    async def eq_save_as(self, name: str) -> dict[str, Any]:
        name = str(name).strip()
        if not name:
            return self._answer("Enter a name for the preset")
        if name.casefold() == "flat":
            return self._answer("Flat is built in; choose another name")
        taken = next((n for n in self._presets if n.casefold() == name.casefold()), None)
        if taken is not None:
            return self._answer(f"A preset named {taken} exists already")
        self._store_preset(name)
        return self._answer(None)

    async def eq_delete(self, name: str) -> dict[str, Any]:
        if name == "Flat":
            return self._answer("Flat is built in and cannot be deleted")
        if name not in self._presets:
            return self._answer(f"No preset named {name}")
        del self._presets[name]
        self._save("eqPresets", {n: list(b) for n, b in self._presets.items()})
        self._log.info("EQ preset %s deleted", name)
        if self._based_on == name:
            self._based_on = None
            self._save_eq()
        if self._selected == name:
            # Flat without touching the on/off switch: deleting is not a tuning change.
            self._bands, self._selected = FLAT, "Flat"
            self._cancel_reset()
            self._save_eq()
            await self._reconcile(user=True)
        return self._answer(None)

    def _store_preset(self, name: str) -> None:
        self._presets[name] = self._bands
        self._save("eqPresets", {n: list(b) for n, b in self._presets.items()})
        self._selected = self._based_on = name
        self._cancel_reset()
        self._save_eq()
        self._log.info("EQ preset %s saved: %s dB", name, " ".join("%+g" % b for b in self._bands))

    def _save_eq(self) -> None:
        """Save the EQ in use with the boot it belongs to; a reboot then starts from Flat."""
        self._save("eqActive", {"bands": list(self._bands), "selected": self._selected,
                                "basedOn": self._based_on, "enabled": self._eq_on,
                                "bootId": self._boot_id})

    def _restore_eq(self, saved: Any) -> None:
        if not isinstance(saved, dict):
            return
        if not self._boot_id:
            self._log.info("EQ starts at Flat: no boot ID to tell a reboot from a restart")
            return
        if saved.get("bootId") != self._boot_id:
            self._log.info("EQ starts at Flat: the Deck rebooted since it was set")
            return
        bands = saved.get("bands")
        if not (isinstance(bands, list) and len(bands) == len(BANDS)
                and all(isinstance(b, (int, float)) and not isinstance(b, bool) for b in bands)):
            return
        self._bands = tuple(max(-12.0, min(12.0, float(b))) for b in bands)
        selected, based_on = saved.get("selected"), saved.get("basedOn")
        self._selected = selected if isinstance(selected, str) and (
            selected == "Flat" or selected in self._presets) else None
        self._based_on = based_on if isinstance(based_on, str) and based_on in self._presets else None
        self._eq_on = saved.get("enabled") is not False

    def _watch_hdmi(self) -> None:
        """Start the unplug timer when HDMI goes away while awake (called on each check)."""
        gap = self._clock.boottime() - self._clock.monotonic()
        if self._hdmi is not None:
            self._hdmi_seen_gap = gap
            return
        if self._hdmi_seen_gap is None:
            return
        seen, self._hdmi_seen_gap = self._hdmi_seen_gap, None
        if gap - seen > SUSPEND_MIN:
            self._log.info("HDMI output gone after a sleep; EQ kept")
        elif self._reset_timer is None and (self._bands != FLAT or self._selected != "Flat"):
            self._reset_timer = asyncio.create_task(self._reset_after_unplug(gap))

    def _cancel_reset(self) -> None:
        """A choice made after the output went away is for the next display: keep it."""
        if self._reset_timer is not None:
            self._reset_timer.cancel()
            self._reset_timer = None

    async def _reset_after_unplug(self, gap: float) -> None:
        # The monotonic clock stops during a suspend, so a sleep right after the output went
        # away holds this timer; the boot-time gap then shows the sleep.
        await self._clock.sleep(HDMI_RESET_DELAY)
        self._reset_timer = None
        if self._clock.boottime() - self._clock.monotonic() - gap > SUSPEND_MIN:
            self._log.info("HDMI output went away as the Deck slept; EQ kept")
            return
        self._log.info("HDMI output unplugged while awake; EQ reset to Flat")
        self._bands, self._selected, self._based_on, self._eq_on = FLAT, "Flat", None, True
        self._save_eq()
        await self._reconcile(user=True)

    def _answer(self, message: str | None) -> dict[str, Any]:
        """The state, plus the outcome of a preset action for the panel to show."""
        return {**self.state(), "message": message}

    async def force_apply(self) -> dict[str, Any]:
        await self._reconcile(user=True, force=True)
        return self.state()

    async def stop(self) -> None:
        """Stop watching, then take our graph off every output: remove it where it is alone,
        else make it neutral."""
        if self._reset_timer is not None:
            self._tasks.append(self._reset_timer)
            self._reset_timer = None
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

    def _graph(self, sink: Sink) -> Graph:
        left, right = balance_gains(self._balance)
        return Graph(left=left, right=right,
                     bands=self._bands if sink.is_hdmi and self._eq_on else FLAT)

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
        self._hdmi = next((s.description for s in snap.sinks if s.is_hdmi and _supported(s)), None)
        self._watch_hdmi()
        if user or self._auto:  # outputs that already hold our graph keep the same balance
            for other in snap.sinks:
                if other is not sink and other.ours is not None and _supported(other):
                    try:
                        await self._ensure(other, self._graph(other), fix=True, force=False)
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
        outcome, wrote = await self._ensure(sink, self._graph(sink), fix=fix, force=force)
        if outcome == "waiting" and user:
            self._requested.add(sink.serial)
        if wrote and not user:
            self._reapplied_at = self._clock.wall()
        return {
            "active": f"Active on {sink.description}",
            "waiting": f"Waiting for audio on {sink.description}",
            "not_applied": "Not applied",
        }[outcome]

    async def _ensure(self, sink: Sink, graph: Graph, *,
                      fix: bool, force: bool) -> tuple[str, bool]:
        """Bring one output's graph to `graph`. Returns the outcome and whether it wrote."""
        serial = sink.serial
        want = graph.controls()
        settling = self._clock.monotonic() - self._loaded_at.get(serial, -math.inf) < LOAD_SETTLE
        if sink.ours is not None or (serial in self._written and (not sink.running or settling)):
            have = sink.ours if sink.ours is not None else self._written[serial]
            diff = {k: v for k, v in want.items() if force or not _same(have.get(k), v)}
            if diff and not fix:
                return "not_applied", False
            if diff:
                await self._audio.set_controls(sink.node_id, diff)
                self._log.info("Set %s on %s", _describe(graph), sink.name)
            self._written[serial] = dict(want)
            return "active", bool(diff)
        if serial in self._written:
            self._log.warning("Our graph was lost on %s", sink.name)
            del self._written[serial]
        if not fix:
            return "not_applied", False
        if not sink.running:
            return "waiting", False
        await self._audio.load_graph(sink.node_id, graph)
        self._written[serial] = dict(want)
        self._loaded_at[serial] = self._clock.monotonic()
        self._requested.discard(serial)
        self._log.info("Loaded our graph on %s with %s", sink.name, _describe(graph))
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


def _load_presets(raw: Any) -> dict[str, tuple[float, ...]]:
    presets: dict[str, tuple[float, ...]] = {}
    if not isinstance(raw, dict):
        return presets
    for name, gains in raw.items():
        ok = (isinstance(name, str) and name.strip() and name.strip().casefold() != "flat"
              and isinstance(gains, list) and len(gains) == len(BANDS)
              and all(isinstance(g, (int, float)) and not isinstance(g, bool) for g in gains))
        if ok:
            presets[name] = tuple(max(-12.0, min(12.0, float(g))) for g in gains)
    return presets


def _clamp(value: Any) -> int:
    try:
        return max(-100, min(100, int(value)))
    except (TypeError, ValueError):
        return 0


def _describe(graph: Graph) -> str:
    text = "balance L %.4f R %.4f" % (graph.left, graph.right)
    if graph.bands != FLAT:
        text += ", EQ %s dB" % " ".join("%+g" % b for b in graph.bands)
    return text
