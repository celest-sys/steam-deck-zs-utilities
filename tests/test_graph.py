import pytest

from zs_utilities.graph import Graph, balance_gains

# The combined balance + EQ graph in the exact syntax PipeWire 1.6.8 accepted on the Deck
# (speaker and Bluetooth sinks), with balance R 25 percent and a flat EQ.
GOLDEN = (
    '{ nodes = [ { type = builtin name = zsu_L_pre label = linear control = { Mult = 0.5625 } } { '
    'type = builtin name = zsu_L_b1 label = bq_lowshelf control = { Freq = 62.0 Q = 0.707 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b2 label = bq_peaking control = { Freq = 125.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b3 label = bq_peaking control = { Freq = 250.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b4 label = bq_peaking control = { Freq = 500.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b5 label = bq_peaking control = { Freq = 1000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b6 label = bq_peaking control = { Freq = 2000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b7 label = bq_peaking control = { Freq = 4000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b8 label = bq_highshelf control = { Freq = 8000.0 Q = 0.707 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_pre label = linear control = { Mult = 1.0 } } { '
    'type = builtin name = zsu_R_b1 label = bq_lowshelf control = { Freq = 62.0 Q = 0.707 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b2 label = bq_peaking control = { Freq = 125.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b3 label = bq_peaking control = { Freq = 250.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b4 label = bq_peaking control = { Freq = 500.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b5 label = bq_peaking control = { Freq = 1000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b6 label = bq_peaking control = { Freq = 2000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b7 label = bq_peaking control = { Freq = 4000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b8 label = bq_highshelf control = { Freq = 8000.0 Q = 0.707 Gain = 0.0 } } ] links = [ { output = "zsu_L_pre:Out" input = "zsu_L_b1:In" } { '
    'output = "zsu_L_b1:Out" input = "zsu_L_b2:In" } { '
    'output = "zsu_L_b2:Out" input = "zsu_L_b3:In" } { '
    'output = "zsu_L_b3:Out" input = "zsu_L_b4:In" } { '
    'output = "zsu_L_b4:Out" input = "zsu_L_b5:In" } { '
    'output = "zsu_L_b5:Out" input = "zsu_L_b6:In" } { '
    'output = "zsu_L_b6:Out" input = "zsu_L_b7:In" } { '
    'output = "zsu_L_b7:Out" input = "zsu_L_b8:In" } { '
    'output = "zsu_R_pre:Out" input = "zsu_R_b1:In" } { '
    'output = "zsu_R_b1:Out" input = "zsu_R_b2:In" } { '
    'output = "zsu_R_b2:Out" input = "zsu_R_b3:In" } { '
    'output = "zsu_R_b3:Out" input = "zsu_R_b4:In" } { '
    'output = "zsu_R_b4:Out" input = "zsu_R_b5:In" } { '
    'output = "zsu_R_b5:Out" input = "zsu_R_b6:In" } { '
    'output = "zsu_R_b6:Out" input = "zsu_R_b7:In" } { '
    'output = "zsu_R_b7:Out" input = "zsu_R_b8:In" } ] inputs = [ "zsu_L_pre:In" "zsu_R_pre:In" ] outputs = [ "zsu_L_b8:Out" "zsu_R_b8:Out" ] }'
)


@pytest.mark.parametrize("value, left, right", [
    (0, 1.0, 1.0),
    (25, 0.5625, 1.0),
    (-50, 1.0, 0.25),
    (100, 0.0, 1.0),
    (-100, 1.0, 0.0),
])
def test_balance_follows_the_android_curve(value, left, right):
    assert balance_gains(value) == pytest.approx((left, right))


def test_the_graph_text_matches_the_syntax_proven_on_the_deck():
    assert Graph(left=0.5625, right=1.0).text() == GOLDEN


def test_the_largest_graph_fits_pipewire_1_6_8s_4095_byte_limit():
    assert len(Graph(left=0.123457, right=0.654321, bands=(-11.5,) * 8).text().encode()) <= 4095


def test_controls_hold_each_sides_gain_and_each_band():
    controls = Graph(left=1.0, right=0.25).controls()

    assert controls["zsu_L_pre:Mult"] == 1.0
    assert controls["zsu_R_pre:Mult"] == 0.25
    assert [controls[f"zsu_{side}_b{n}:Gain"] for side in "LR" for n in range(1, 9)] == [0.0] * 16
    assert len(controls) == 18


# Balance R 25 percent with an EQ whose largest boost is 3 dB, so the preamp is -3 dB:
# each side's gain stage carries 10^(-3/20) = 0.707946.
GOLDEN_EQ = (
    '{ nodes = [ { type = builtin name = zsu_L_pre label = linear control = { Mult = 0.39822 } } { '
    'type = builtin name = zsu_L_b1 label = bq_lowshelf control = { Freq = 62.0 Q = 0.707 Gain = 3.0 } } { '
    'type = builtin name = zsu_L_b2 label = bq_peaking control = { Freq = 125.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b3 label = bq_peaking control = { Freq = 250.0 Q = 1.41 Gain = -2.0 } } { '
    'type = builtin name = zsu_L_b4 label = bq_peaking control = { Freq = 500.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b5 label = bq_peaking control = { Freq = 1000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b6 label = bq_peaking control = { Freq = 2000.0 Q = 1.41 Gain = 1.5 } } { '
    'type = builtin name = zsu_L_b7 label = bq_peaking control = { Freq = 4000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_L_b8 label = bq_highshelf control = { Freq = 8000.0 Q = 0.707 Gain = -6.0 } } { '
    'type = builtin name = zsu_R_pre label = linear control = { Mult = 0.707946 } } { '
    'type = builtin name = zsu_R_b1 label = bq_lowshelf control = { Freq = 62.0 Q = 0.707 Gain = 3.0 } } { '
    'type = builtin name = zsu_R_b2 label = bq_peaking control = { Freq = 125.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b3 label = bq_peaking control = { Freq = 250.0 Q = 1.41 Gain = -2.0 } } { '
    'type = builtin name = zsu_R_b4 label = bq_peaking control = { Freq = 500.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b5 label = bq_peaking control = { Freq = 1000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b6 label = bq_peaking control = { Freq = 2000.0 Q = 1.41 Gain = 1.5 } } { '
    'type = builtin name = zsu_R_b7 label = bq_peaking control = { Freq = 4000.0 Q = 1.41 Gain = 0.0 } } { '
    'type = builtin name = zsu_R_b8 label = bq_highshelf control = { Freq = 8000.0 Q = 0.707 Gain = -6.0 } } ] links = [ { output = "zsu_L_pre:Out" input = "zsu_L_b1:In" } { '
    'output = "zsu_L_b1:Out" input = "zsu_L_b2:In" } { '
    'output = "zsu_L_b2:Out" input = "zsu_L_b3:In" } { '
    'output = "zsu_L_b3:Out" input = "zsu_L_b4:In" } { '
    'output = "zsu_L_b4:Out" input = "zsu_L_b5:In" } { '
    'output = "zsu_L_b5:Out" input = "zsu_L_b6:In" } { '
    'output = "zsu_L_b6:Out" input = "zsu_L_b7:In" } { '
    'output = "zsu_L_b7:Out" input = "zsu_L_b8:In" } { '
    'output = "zsu_R_pre:Out" input = "zsu_R_b1:In" } { '
    'output = "zsu_R_b1:Out" input = "zsu_R_b2:In" } { '
    'output = "zsu_R_b2:Out" input = "zsu_R_b3:In" } { '
    'output = "zsu_R_b3:Out" input = "zsu_R_b4:In" } { '
    'output = "zsu_R_b4:Out" input = "zsu_R_b5:In" } { '
    'output = "zsu_R_b5:Out" input = "zsu_R_b6:In" } { '
    'output = "zsu_R_b6:Out" input = "zsu_R_b7:In" } { '
    'output = "zsu_R_b7:Out" input = "zsu_R_b8:In" } ] inputs = [ "zsu_L_pre:In" "zsu_R_pre:In" ] outputs = [ "zsu_L_b8:Out" "zsu_R_b8:Out" ] }'
)


def test_the_eq_graph_text_matches_the_syntax_proven_on_the_deck():
    graph = Graph(left=0.5625, right=1.0, bands=(3.0, 0.0, -2.0, 0.0, 0.0, 1.5, 0.0, -6.0))

    assert graph.text() == GOLDEN_EQ


def test_the_preamp_drops_by_the_largest_boost():
    graph = Graph(left=0.5, right=1.0, bands=(3.0, 0.0, -2.0, 0.0, 0.0, 4.5, 0.0, -6.0))

    assert graph.preamp_db == -4.5
    assert graph.controls()["zsu_L_pre:Mult"] == pytest.approx(0.5 * 0.595662, abs=1e-6)
    assert graph.controls()["zsu_R_pre:Mult"] == pytest.approx(0.595662, abs=1e-6)


def test_cuts_alone_leave_the_preamp_at_0_db():
    graph = Graph(left=0.25, right=1.0, bands=(-3.0,) * 8)

    assert graph.preamp_db == 0.0
    assert graph.controls()["zsu_L_pre:Mult"] == 0.25
