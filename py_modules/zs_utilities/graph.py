"""The plugin's filter graph: per channel, a gain stage followed by an 8-band EQ, as one graph.

PipeWire 1.6.8 can corrupt its heap when a filter graph is replaced, or removed while another
graph sits on the same node. So the plugin loads this one graph once per output and changes it
only through in-place control updates; "off" means neutral values, not removal.
"""

from dataclasses import dataclass

PREFIX = "zsu_"  # every node of our graph starts with this, which is how read-back finds it

# (builtin label, frequency in Hz, Q): shelves at both ends, one-octave peaking bands between.
BANDS = (
    ("bq_lowshelf", 62, 0.707), ("bq_peaking", 125, 1.41), ("bq_peaking", 250, 1.41),
    ("bq_peaking", 500, 1.41), ("bq_peaking", 1000, 1.41), ("bq_peaking", 2000, 1.41),
    ("bq_peaking", 4000, 1.41), ("bq_highshelf", 8000, 0.707),
)
FLAT = (0.0,) * len(BANDS)


def balance_gains(value: int) -> tuple[float, float]:
    """Left and right linear gains for a balance from -100 (full left) to +100 (full right).

    The near side stays at 1; the far side follows Android's curve, (1 - |b|)^2.
    """
    b = max(-100, min(100, value)) / 100
    if b > 0:
        return (1 - b) ** 2, 1.0
    if b < 0:
        return 1.0, (1 + b) ** 2
    return 1.0, 1.0


def _num(v: float) -> str:
    return repr(round(float(v), 6))


def _names(side: str) -> list[str]:
    return [f"{PREFIX}{side}_pre"] + [f"{PREFIX}{side}_b{n}" for n in range(1, len(BANDS) + 1)]


@dataclass(frozen=True)
class Graph:
    left: float = 1.0  # balance gains, linear
    right: float = 1.0
    bands: tuple[float, ...] = FLAT  # dB per band

    @property
    def preamp_db(self) -> float:
        """Minus the largest boost, so a boost never clips; 0 when nothing is boosted."""
        boost = max(self.bands)
        return -boost if boost > 0 else 0.0

    def _mults(self) -> tuple[float, float]:
        # One gain stage per side carries both the balance and the preamp.
        pre = 10 ** (self.preamp_db / 20)
        return self.left * pre, self.right * pre

    def controls(self) -> dict[str, float]:
        """The values in-place updates set and read-back reports, keyed `node:port`."""
        left, right = self._mults()
        out = {f"{PREFIX}L_pre:Mult": left, f"{PREFIX}R_pre:Mult": right}
        for side in "LR":
            for name, gain in zip(_names(side)[1:], self.bands):
                out[f"{name}:Gain"] = gain
        return out

    def text(self) -> str:
        """The SPA-JSON graph description. Must stay within 4095 bytes on PipeWire 1.6.8."""
        nodes, links = [], []
        for side, mult in zip("LR", self._mults()):
            names = _names(side)
            nodes.append(_node(names[0], "linear", [("Mult", mult)]))
            for name, (label, freq, q), gain in zip(names[1:], BANDS, self.bands):
                nodes.append(_node(name, label, [("Freq", freq), ("Q", q), ("Gain", gain)]))
            links += [f'{{ output = "{a}:Out" input = "{b}:In" }}' for a, b in zip(names, names[1:])]
        first, last = _names("L")[0], _names("L")[-1]
        first_r, last_r = _names("R")[0], _names("R")[-1]
        return (f'{{ nodes = [ {" ".join(nodes)} ] links = [ {" ".join(links)} ] '
                f'inputs = [ "{first}:In" "{first_r}:In" ] outputs = [ "{last}:Out" "{last_r}:Out" ] }}')


def _node(name: str, label: str, controls: list[tuple[str, float]]) -> str:
    ctl = " ".join(f"{k} = {_num(v)}" for k, v in controls)
    return f"{{ type = builtin name = {name} label = {label} control = {{ {ctl} }} }}"
