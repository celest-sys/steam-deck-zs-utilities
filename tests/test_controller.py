import asyncio
import logging

import pytest

from fake_audio import FakeAudioSystem, FakeClock
from zs_utilities.controller import Controller
from zs_utilities.settings import Settings


class Rig:
    """A controller over a fake audio system, with the states it emitted."""

    def __init__(self, tmp_path):
        self.boot_id = "boot-1"
        self.audio = FakeAudioSystem()
        self.clock = FakeClock()
        self.path = tmp_path / "settings.json"
        self.states: list[dict] = []
        self.emit_error: Exception | None = None  # raised by the panel push while set
        self.controller = self.new_controller()

    def new_controller(self) -> Controller:
        async def emit(state):
            if self.emit_error is not None:
                raise self.emit_error
            self.states.append(state)
        return Controller(self.audio, Settings(str(self.path)), emit=emit,
                          log=logging.getLogger("test"), clock=self.clock, boot_id=self.boot_id)

    @property
    def status(self) -> str:
        return self.controller.state()["status"]


@pytest.fixture
def rig(tmp_path):
    r = Rig(tmp_path)
    r.audio.add("speaker", description="Speaker")
    return r


def scenario(body):
    """Run an async test body; the rule-breaking calls the fake saw must stay empty."""
    def test(rig):
        asyncio.run(body(rig))
        assert rig.audio.violations == []
    test.__name__ = body.__name__
    return test


@scenario
async def test_slider_installs_the_balance_on_the_default_output(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.status == "Active on Speaker"
    assert rig.states[-1]["status"] == "Active on Speaker"
    assert rig.states[-1]["balance"] == 25


@scenario
async def test_full_left_mutes_the_right_side(rig):
    await rig.controller.start()
    await rig.controller.set_balance(-100)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 0.0))


@scenario
async def test_center_leaves_a_neutral_graph_instead_of_removing_it(rig):
    await rig.controller.start()
    await rig.controller.set_balance(40)
    await rig.controller.set_balance(0)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))
    assert rig.status == "Active on Speaker"


@scenario
async def test_slider_moves_update_the_graph_in_place(rig):
    await rig.controller.start()
    for value in (10, 30, 60, -20, -80):
        await rig.controller.set_balance(value)
        rig.clock.now += 0.05

    assert rig.audio.loads == 1  # the fake also records any replace as a violation
    assert rig.audio.gains("speaker") == pytest.approx((1.0, 0.04))


@pytest.mark.parametrize("kind", ["mono", "5.1", "virtual"])
def test_an_unsupported_default_output_gets_no_graph(rig, kind):
    shapes = {"mono": dict(channels=("MONO",)),
              "5.1": dict(channels=("FL", "FR", "FC", "LFE", "RL", "RR")),
              "virtual": dict(hardware=False)}
    rig.audio.add("other", **shapes[kind])
    rig.audio.default = "other"

    async def go():
        await rig.controller.start()
        await rig.controller.set_balance(50)
    asyncio.run(go())

    assert rig.audio.sink("other").graph is None
    assert rig.status == "Unsupported output"
    assert rig.audio.violations == []


@scenario
async def test_force_apply_reloads_a_graph_lost_from_a_running_output(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.sink("speaker").graph = None  # something cleared it
    rig.clock.now += 15

    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.status == "Active on Speaker"


@scenario
async def test_force_apply_fixes_wrong_values_in_place(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.sink("speaker").graph["zsu_L_pre:Mult"] = 1.0

    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.audio.loads == 1


@scenario
async def test_a_graph_still_settling_after_its_load_is_not_loaded_twice(rig):
    rig.audio.sink("speaker").visible = False  # read-back lags right after the load
    await rig.controller.start()
    rig.audio.sink("speaker").visible = False
    rig.clock.now += 0.5

    await rig.controller.force_apply()

    assert rig.audio.loads == 1


@scenario
async def test_an_idle_output_without_our_graph_waits_for_audio(rig):
    rig.audio.set_running("speaker", False)
    await rig.controller.start()
    await rig.controller.set_balance(25)

    assert rig.audio.sink("speaker").graph is None
    assert rig.status == "Waiting for audio on Speaker"

    rig.audio.set_running("speaker", True)
    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))


@scenario
async def test_an_idle_output_that_shows_our_graph_is_updated_in_place(rig):
    await rig.controller.start()
    rig.audio.set_running("speaker", False)

    await rig.controller.set_balance(-50)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 0.25))
    assert rig.audio.loads == 1


@scenario
async def test_other_outputs_holding_our_graph_follow_the_slider(rig):
    rig.audio.add("headphones", description="Headphones")
    await rig.controller.start()  # speaker gets the graph
    rig.audio.default = "headphones"
    await rig.controller.set_balance(25)  # headphones get it; speaker follows in place

    assert rig.audio.gains("headphones") == pytest.approx((0.5625, 1.0))
    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))


@scenario
async def test_balance_is_saved_and_reapplied_by_a_fresh_controller(rig):
    await rig.controller.start()
    await rig.controller.set_balance(-30)
    rig.audio.recreate("speaker")  # a reboot or Decky restart leaves no graph

    rig.controller = rig.new_controller()
    await rig.controller.start()

    assert rig.controller.state()["balance"] == -30
    assert rig.audio.gains("speaker") == pytest.approx((1.0, 0.49))


@scenario
async def test_unload_removes_a_lone_graph_and_neutralises_one_next_to_another(rig):
    rig.audio.add("hdmi", description="TV", foreign=True)
    await rig.controller.start()
    rig.audio.default = "hdmi"
    await rig.controller.set_balance(25)

    await rig.controller.stop()

    assert rig.audio.sink("speaker").graph is None
    assert rig.audio.gains("hdmi") == pytest.approx((1.0, 1.0))  # the fake flags removal here


@scenario
async def test_a_failed_apply_reports_an_error_and_works_next_time(rig):
    await rig.controller.start()
    rig.audio.fail = RuntimeError("pw-cli failed: timed out")

    state = await rig.controller.set_balance(25)  # must not raise

    assert state["status"] == "Error: pw-cli failed: timed out"
    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))

    rig.audio.fail = None
    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.status == "Active on Speaker"


@scenario
async def test_force_apply_resends_values_that_read_back_cannot_confirm(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    speaker = rig.audio.sink("speaker")
    rig.audio.set_running("speaker", False)
    speaker.visible = False  # suspended and not reported
    speaker.graph["zsu_L_pre:Mult"] = 1.0

    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.audio.loads == 1


# --- auto-correct ---

@scenario
async def test_a_burst_of_events_reinstalls_once_after_the_debounce(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.recreate("speaker")  # resume from sleep: same output, new node, no graph
    for _ in range(5):
        rig.audio.push()

    await rig.clock.advance(0.2)
    assert rig.audio.sink("speaker").graph is None

    await rig.clock.advance(0.1)
    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.audio.loads == 2
    await rig.controller.stop()


@scenario
async def test_the_safety_check_catches_a_loss_no_event_reported(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.recreate("speaker")

    await rig.clock.advance(29)
    assert rig.audio.sink("speaker").graph is None

    await rig.clock.advance(1.5)
    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    await rig.controller.stop()


@scenario
async def test_switching_the_default_output_moves_the_balance_there(rig):
    rig.audio.add("headphones", description="Headphones")
    await rig.controller.start()
    await rig.controller.set_balance(-50)

    rig.audio.default = "headphones"
    rig.audio.push("Event 'change' on server #-1")
    await rig.clock.advance(1)

    assert rig.audio.gains("headphones") == pytest.approx((1.0, 0.25))
    assert rig.status == "Active on Headphones"
    await rig.controller.stop()


@scenario
async def test_volume_changes_on_an_intact_graph_change_nothing(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    before = dict(rig.audio.sink("speaker").graph)
    for _ in range(10):
        rig.audio.push()
        await rig.clock.advance(0.1)
    await rig.clock.advance(1)

    assert rig.audio.loads == 1
    assert rig.audio.sink("speaker").graph == before
    assert rig.controller.state()["reappliedAt"] is None
    await rig.controller.stop()


@scenario
async def test_an_automatic_reapply_shows_its_time(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    assert rig.controller.state()["reappliedAt"] is None  # the user's own changes do not count

    rig.audio.recreate("speaker")
    rig.audio.push()
    await rig.clock.advance(0.3)

    state = rig.controller.state()
    assert state["status"] == "Active on Speaker"
    assert state["reappliedAt"] == pytest.approx(rig.clock.wall(), abs=0.1)
    assert rig.states[-1] == state
    await rig.controller.stop()


@scenario
async def test_with_auto_correct_off_a_loss_is_reported_but_left_alone(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    await rig.controller.set_auto_correct(False)
    rig.audio.recreate("speaker")
    rig.audio.push()
    await rig.clock.advance(31)

    assert rig.audio.sink("speaker").graph is None
    assert rig.status == "Not applied"

    await rig.controller.force_apply()

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    await rig.controller.stop()


@scenario
async def test_with_auto_correct_off_the_slider_still_applies(rig):
    await rig.controller.start()
    await rig.controller.set_auto_correct(False)
    rig.audio.recreate("speaker")

    await rig.controller.set_balance(-25)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 0.5625))
    await rig.controller.stop()


@scenario
async def test_auto_correct_is_on_by_default_and_saved(rig):
    assert rig.controller.state()["autoCorrect"] is True
    await rig.controller.start()
    await rig.controller.set_auto_correct(False)
    await rig.controller.stop()

    assert rig.new_controller().state()["autoCorrect"] is False


@scenario
async def test_a_failed_reapply_is_retried_on_the_next_check(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.recreate("speaker")
    rig.audio.fail = RuntimeError("pw-dump failed: Connection refused")
    rig.audio.push()
    await rig.clock.advance(0.3)

    assert rig.status == "Error: pw-dump failed: Connection refused"

    rig.audio.fail = None
    await rig.clock.advance(30)

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert rig.status == "Active on Speaker"
    await rig.controller.stop()


@scenario
async def test_an_output_that_starts_playing_gets_the_graph(rig):
    rig.audio.set_running("speaker", False)
    await rig.controller.start()
    await rig.controller.set_balance(25)
    assert rig.status == "Waiting for audio on Speaker"

    rig.audio.set_running("speaker", True)
    rig.audio.push()
    await rig.clock.advance(0.3)

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    await rig.controller.stop()


@scenario
async def test_a_requested_apply_waits_for_audio_even_with_auto_correct_off(rig):
    await rig.controller.start()
    await rig.controller.set_auto_correct(False)
    rig.audio.recreate("speaker")
    rig.audio.set_running("speaker", False)
    await rig.controller.force_apply()
    assert rig.status == "Waiting for audio on Speaker"

    rig.audio.set_running("speaker", True)
    rig.audio.push()
    await rig.clock.advance(0.3)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))
    assert rig.status == "Active on Speaker"
    await rig.controller.stop()


@scenario
async def test_stop_ends_the_watch(rig):
    await rig.controller.start()
    await rig.clock.advance(1)
    await rig.controller.stop()
    rig.audio.recreate("speaker")
    rig.audio.push()
    await rig.clock.advance(60)

    assert rig.audio.events_closed
    assert rig.audio.sink("speaker").graph is None


@scenario
async def test_with_auto_correct_off_events_touch_no_output(rig):
    rig.audio.add("headphones", description="Headphones")
    await rig.controller.start()
    rig.audio.default = "headphones"
    await rig.controller.set_balance(25)  # both outputs now hold the graph
    await rig.controller.set_auto_correct(False)
    rig.audio.sink("speaker").graph["zsu_L_pre:Mult"] = 1.0
    rig.audio.push()
    await rig.clock.advance(31)

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))
    await rig.controller.stop()


# --- review fixes ---

@scenario
async def test_unload_never_removes_from_an_idle_output(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.audio.set_running("speaker", False)
    rig.audio.sink("speaker").foreign = True
    rig.audio.sink("speaker").foreign_seen = False

    await rig.controller.stop()

    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))


@scenario
async def test_outputs_holding_our_graph_follow_the_slider_behind_a_virtual_default(rig):
    rig.audio.add("jamesdsp", hardware=False)
    await rig.controller.start()  # speaker gets the graph
    rig.audio.default = "jamesdsp"

    await rig.controller.set_balance(50)

    assert rig.audio.gains("speaker") == pytest.approx((0.25, 1.0))
    assert rig.status == "Unsupported output"


@scenario
async def test_a_failing_state_push_does_not_stop_auto_correct(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    rig.emit_error = ConnectionError("frontend gone")
    rig.audio.recreate("speaker")
    rig.audio.push()
    await rig.clock.advance(0.3)
    rig.audio.recreate("speaker")
    rig.audio.push()
    await rig.clock.advance(0.3)

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    await rig.controller.stop()


@scenario
async def test_a_failing_other_output_does_not_hide_the_default_status(rig):
    rig.audio.add("headphones", description="Headphones")
    await rig.controller.start()  # speaker holds our graph
    rig.audio.default = "headphones"
    await rig.controller.set_balance(25)
    speaker = rig.audio.sink("speaker")

    async def refuse(node_id, controls, _orig=rig.audio.set_controls):
        if node_id == speaker.node_id:
            raise RuntimeError("pw-cli failed: no such node")
        await _orig(node_id, controls)
    rig.audio.set_controls = refuse
    await rig.controller.set_balance(-25)

    assert rig.audio.gains("headphones") == pytest.approx((1.0, 0.5625))
    assert rig.status == "Active on Headphones"


@pytest.mark.parametrize("saved, expected", [("abc", 0), (500, 100), (-7.6, -7), (None, 0)])
def test_a_damaged_saved_balance_falls_back_safely(tmp_path, saved, expected):
    (tmp_path / "settings.json").write_text(__import__("json").dumps({"balance": saved}))

    assert Rig(tmp_path).controller.state()["balance"] == expected


@scenario
async def test_a_failed_save_still_applies_the_balance(rig):
    await rig.controller.start()
    rig.path.parent.chmod(0o500)
    try:
        state = await rig.controller.set_balance(25)
    finally:
        rig.path.parent.chmod(0o700)

    assert rig.audio.gains("speaker") == pytest.approx((0.5625, 1.0))
    assert state["status"] == "Active on Speaker"


# --- EQ ---

FLAT8 = (0.0,) * 8


@pytest.fixture
def docked(rig):
    rig.audio.add("hdmi", description="TV", is_hdmi=True)
    rig.audio.default = "hdmi"
    return rig


def eq_scenario(body):
    def test(docked):
        asyncio.run(body(docked))
        assert docked.audio.violations == []
    test.__name__ = body.__name__
    return test


@eq_scenario
async def test_the_eq_shapes_the_hdmi_output_live(rig):
    await rig.controller.start()
    await rig.controller.eq_set_band(0, 4.0)
    await rig.controller.eq_set_band(7, -3.5)

    assert rig.audio.bands("hdmi") == (4.0, 0, 0, 0, 0, 0, 0, -3.5)
    assert rig.audio.loads == 1  # live changes are in place


@eq_scenario
async def test_the_preamp_drops_by_the_largest_boost_alongside_balance(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    await rig.controller.eq_set_band(3, 6.0)
    await rig.controller.eq_set_band(5, 2.0)

    assert rig.audio.gains("hdmi") == pytest.approx((0.5625 * 0.501187, 0.501187), abs=1e-6)
    eq = rig.controller.state()["eq"]
    assert eq["preampDb"] == -6.0
    assert eq["bands"] == [0, 0, 0, 6.0, 0, 2.0, 0, 0]


@eq_scenario
async def test_the_eq_never_reaches_other_outputs(rig):
    await rig.controller.start()
    await rig.controller.eq_set_band(2, 5.0)
    rig.audio.default = "speaker"
    await rig.controller.force_apply()

    assert rig.audio.bands("speaker") == FLAT8
    assert rig.audio.gains("speaker") == pytest.approx((1.0, 1.0))  # no preamp either
    assert rig.audio.bands("hdmi")[2] == 5.0


@eq_scenario
async def test_an_hdmi_output_connected_later_gets_the_current_eq(rig):
    rig.audio.unplug("hdmi")
    await rig.controller.start()
    await rig.controller.eq_set_band(1, -2.5)
    assert rig.controller.state()["eq"]["hdmi"] is None

    rig.audio.add("hdmi", description="TV", is_hdmi=True)
    rig.audio.default = "hdmi"
    rig.audio.push("Event 'change' on server #-1")
    await rig.clock.advance(0.3)

    assert rig.audio.bands("hdmi") == (0, -2.5, 0, 0, 0, 0, 0, 0)
    assert rig.controller.state()["eq"]["hdmi"] == "TV"
    await rig.controller.stop()


@eq_scenario
async def test_flat_zeroes_the_bands_in_place(rig):
    await rig.controller.start()
    await rig.controller.eq_set_band(4, 9.0)
    assert rig.controller.state()["eq"]["selected"] is None  # Unsaved

    await rig.controller.eq_select("Flat")

    assert rig.audio.bands("hdmi") == FLAT8
    assert rig.audio.gains("hdmi") == pytest.approx((1.0, 1.0))
    assert rig.audio.loads == 1
    assert rig.controller.state()["eq"]["selected"] == "Flat"


@eq_scenario
async def test_band_values_stay_within_12_db_in_half_db_steps(rig):
    await rig.controller.start()
    await rig.controller.eq_set_band(0, 20)
    await rig.controller.eq_set_band(1, -13)
    await rig.controller.eq_set_band(2, 1.3)

    assert rig.controller.state()["eq"]["bands"][:3] == [12.0, -12.0, 1.5]


# --- EQ presets ---

async def tuned(rig, *gains):
    for i, db in enumerate(gains):
        await rig.controller.eq_set_band(i, db)


@eq_scenario
async def test_save_as_names_the_current_sliders(rig):
    await rig.controller.start()
    await tuned(rig, 3.0, 1.0)

    result = await rig.controller.eq_save_as("  Lisbon flat TV ")

    assert result["message"] is None
    assert result["eq"]["selected"] == "Lisbon flat TV"
    assert result["eq"]["presets"] == ["Lisbon flat TV"]


@eq_scenario
async def test_picking_a_preset_applies_it_live(rig):
    await rig.controller.start()
    await tuned(rig, 3.0, 1.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_select("Flat")

    await rig.controller.eq_select("Lisbon")

    assert rig.audio.bands("hdmi") == (3.0, 1.0, 0, 0, 0, 0, 0, 0)
    assert rig.controller.state()["eq"]["selected"] == "Lisbon"
    assert rig.audio.loads == 1


@eq_scenario
async def test_moving_a_slider_after_picking_leaves_the_preset_alone(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")

    await rig.controller.eq_set_band(5, -4.0)
    assert rig.controller.state()["eq"]["selected"] is None

    await rig.controller.eq_select("Lisbon")
    assert rig.audio.bands("hdmi") == (3.0, 0, 0, 0, 0, 0, 0, 0)


@pytest.mark.parametrize("name, message", [
    ("", "Enter a name for the preset"),
    ("   ", "Enter a name for the preset"),
    ("Flat", "Flat is built in; choose another name"),
    (" flat ", "Flat is built in; choose another name"),
    ("Lisbon", "A preset named Lisbon exists already"),
    ("LISBON ", "A preset named Lisbon exists already"),
])
def test_save_as_rejects_bad_names(docked, name, message):
    async def go():
        await docked.controller.start()
        await tuned(docked, 2.0)
        await docked.controller.eq_save_as("Lisbon")
        await tuned(docked, -2.0)
        result = await docked.controller.eq_save_as(name)

        assert result["message"] == message
        assert result["eq"]["presets"] == ["Lisbon"]
        assert result["eq"]["selected"] is None
    asyncio.run(go())


@eq_scenario
async def test_save_overwrites_the_selected_preset(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_select("Lisbon")
    await rig.controller.eq_set_band(1, 2.5)  # Unsaved now, but Lisbon was the last pick

    result = await rig.controller.eq_save()

    assert result["message"] is None
    assert result["eq"]["selected"] == "Lisbon"
    await rig.controller.eq_select("Flat")
    await rig.controller.eq_select("Lisbon")
    assert rig.audio.bands("hdmi") == (3.0, 2.5, 0, 0, 0, 0, 0, 0)


@eq_scenario
async def test_save_without_a_picked_preset_asks_for_a_name(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)

    result = await rig.controller.eq_save()

    assert result["message"] == "Enter a name for the preset"
    assert result["eq"]["presets"] == []


@eq_scenario
async def test_delete_removes_the_selected_preset_and_selects_flat(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")

    result = await rig.controller.eq_delete("Lisbon")

    assert result["eq"]["presets"] == []
    assert result["eq"]["selected"] == "Flat"
    assert rig.audio.bands("hdmi") == FLAT8


@eq_scenario
async def test_deleting_another_preset_keeps_the_sound(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")
    await tuned(rig, -1.0)
    await rig.controller.eq_save_as("Porto")

    result = await rig.controller.eq_delete("Lisbon")

    assert result["eq"]["presets"] == ["Porto"]
    assert result["eq"]["selected"] == "Porto"
    assert rig.audio.bands("hdmi") == (-1.0, 0, 0, 0, 0, 0, 0, 0)


@eq_scenario
async def test_flat_cannot_be_deleted_or_overwritten(rig):
    await rig.controller.start()

    assert (await rig.controller.eq_delete("Flat"))["message"] == "Flat is built in and cannot be deleted"
    await tuned(rig, 3.0)
    await rig.controller.eq_select("Flat")
    assert (await rig.controller.eq_save())["message"] == "Enter a name for the preset"
    assert rig.audio.bands("hdmi") == FLAT8


@eq_scenario
async def test_presets_survive_a_reload(rig):
    await rig.controller.start()
    await tuned(rig, 3.0, -1.5)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.stop()

    rig.controller = rig.new_controller()
    await rig.controller.start()
    await rig.controller.eq_select("Lisbon")

    assert rig.audio.bands("hdmi") == (3.0, -1.5, 0, 0, 0, 0, 0, 0)


def test_damaged_saved_presets_are_skipped(tmp_path):
    (tmp_path / "settings.json").write_text(__import__("json").dumps({"eqPresets": {
        "Good": [1, 2, 3, 4, 5, 6, 7, 8], "Short": [1, 2], "Words": ["a"] * 8, "Flat": [1] * 8}}))

    assert Rig(tmp_path).controller.state()["eq"]["presets"] == ["Good"]


# --- EQ reset rules ---

@eq_scenario
async def test_the_eq_survives_a_decky_restart(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_set_band(1, -2.0)
    await rig.controller.stop()

    rig.controller = rig.new_controller()  # same boot
    await rig.controller.start()

    eq = rig.controller.state()["eq"]
    assert (eq["selected"], eq["basedOn"]) == (None, "Lisbon")
    assert rig.audio.bands("hdmi") == (3.0, -2.0, 0, 0, 0, 0, 0, 0)


@eq_scenario
async def test_a_reboot_resets_the_eq_to_flat_but_keeps_the_presets(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.stop()
    rig.audio.recreate("hdmi")

    rig.boot_id = "boot-2"
    rig.controller = rig.new_controller()
    await rig.controller.start()

    eq = rig.controller.state()["eq"]
    assert (eq["selected"], eq["presets"]) == ("Flat", ["Lisbon"])
    assert rig.audio.bands("hdmi") == FLAT8


@eq_scenario
async def test_unplugging_hdmi_while_awake_resets_to_flat_after_10_s(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    rig.audio.unplug("hdmi")
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(5)
    assert rig.controller.state()["eq"]["bands"][0] == 3.0

    await rig.clock.advance(6)

    assert rig.controller.state()["eq"]["selected"] == "Flat"
    assert rig.states[-1]["eq"]["bands"] == list(FLAT8)  # the panel hears of it
    await rig.controller.stop()


@eq_scenario
async def test_a_replug_within_the_10_s_still_resets(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    rig.audio.unplug("hdmi")
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(3)
    rig.audio.add("hdmi", description="Other TV", is_hdmi=True)
    rig.audio.default = "hdmi"
    rig.audio.push("Event 'new' on sink #60")
    await rig.clock.advance(3)
    assert rig.audio.bands("hdmi") == (3.0, 0, 0, 0, 0, 0, 0, 0)

    await rig.clock.advance(5)

    assert rig.controller.state()["eq"]["selected"] == "Flat"
    assert rig.audio.bands("hdmi") == FLAT8  # in place on the replugged output
    await rig.controller.stop()


@eq_scenario
async def test_hdmi_going_away_as_the_deck_sleeps_keeps_the_eq(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    rig.audio.unplug("hdmi")  # the display turns off just before the suspend
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(1)
    rig.clock.suspend(8 * 3600)
    await rig.clock.advance(20)

    assert rig.controller.state()["eq"]["bands"][0] == 3.0
    await rig.controller.stop()


@eq_scenario
async def test_hdmi_found_gone_after_a_resume_keeps_the_eq(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    rig.clock.suspend(8 * 3600)  # asleep while docked; the output is gone on waking
    rig.audio.unplug("hdmi")
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(20)

    assert rig.controller.state()["eq"]["bands"][0] == 3.0
    await rig.controller.stop()


@eq_scenario
async def test_an_eq_choice_made_after_the_unplug_is_not_wiped(rig):
    await rig.controller.start()
    await tuned(rig, 3.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_select("Flat")
    await tuned(rig, -2.0)
    rig.audio.unplug("hdmi")
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(3)

    await rig.controller.eq_select("Lisbon")  # getting ready for the next display
    await rig.clock.advance(10)

    assert rig.controller.state()["eq"]["selected"] == "Lisbon"
    await rig.controller.stop()


def test_a_damaged_saved_eq_state_starts_flat(tmp_path):
    (tmp_path / "settings.json").write_text(__import__("json").dumps({"eqActive": {
        "bootId": "boot-1", "bands": [1, 0, 0, 0, 0, 0, 0, 0], "selected": ["x"], "basedOn": {"y": 1}}}))

    eq = Rig(tmp_path).controller.state()["eq"]

    assert (eq["bands"][0], eq["selected"], eq["basedOn"]) == (1.0, None, None)


# --- EQ on/off ---

@eq_scenario
async def test_switching_the_eq_off_plays_flat_and_keeps_the_tuning(rig):
    await rig.controller.start()
    await rig.controller.set_balance(25)
    await tuned(rig, 6.0, -2.0)
    await rig.controller.eq_save_as("Lisbon")

    state = await rig.controller.eq_set_enabled(False)

    assert rig.audio.bands("hdmi") == FLAT8
    assert rig.audio.gains("hdmi") == pytest.approx((0.5625, 1.0))  # no preamp, balance kept
    eq = state["eq"]
    assert (eq["enabled"], eq["selected"], eq["bands"][:2]) == (False, "Lisbon", [6.0, -2.0])
    assert rig.audio.loads == 1


@eq_scenario
async def test_switching_the_eq_back_on_restores_the_tuning(rig):
    await rig.controller.start()
    await tuned(rig, 6.0, -2.0)
    await rig.controller.eq_set_enabled(False)

    await rig.controller.eq_set_enabled(True)

    assert rig.audio.bands("hdmi") == (6.0, -2.0, 0, 0, 0, 0, 0, 0)
    assert rig.audio.loads == 1


@eq_scenario
async def test_an_edit_while_off_turns_the_eq_back_on(rig):
    await rig.controller.start()
    await tuned(rig, 6.0)
    await rig.controller.eq_set_enabled(False)

    await rig.controller.eq_set_band(1, 3.0)

    assert rig.controller.state()["eq"]["enabled"] is True
    assert rig.audio.bands("hdmi") == (6.0, 3.0, 0, 0, 0, 0, 0, 0)


@eq_scenario
async def test_picking_a_preset_while_off_turns_the_eq_back_on(rig):
    await rig.controller.start()
    await tuned(rig, 6.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_set_enabled(False)

    await rig.controller.eq_select("Lisbon")

    assert rig.controller.state()["eq"]["enabled"] is True
    assert rig.audio.bands("hdmi")[0] == 6.0


@eq_scenario
async def test_the_eq_switch_survives_a_decky_restart(rig):
    await rig.controller.start()
    await tuned(rig, 6.0)
    await rig.controller.eq_set_enabled(False)
    await rig.controller.stop()

    rig.controller = rig.new_controller()
    await rig.controller.start()

    assert rig.controller.state()["eq"]["enabled"] is False
    assert rig.audio.bands("hdmi") == FLAT8


@eq_scenario
async def test_a_reset_to_flat_turns_the_eq_back_on(rig):
    await rig.controller.start()
    await tuned(rig, 6.0)
    await rig.controller.eq_set_enabled(False)
    rig.audio.unplug("hdmi")
    rig.audio.push("Event 'remove' on sink #41")
    await rig.clock.advance(11)

    eq = rig.controller.state()["eq"]
    assert (eq["selected"], eq["enabled"]) == ("Flat", True)
    await rig.controller.stop()


@eq_scenario
async def test_deleting_the_selected_preset_leaves_the_switch_alone(rig):
    await rig.controller.start()
    await tuned(rig, 6.0)
    await rig.controller.eq_save_as("Lisbon")
    await rig.controller.eq_set_enabled(False)

    result = await rig.controller.eq_delete("Lisbon")

    assert (result["eq"]["selected"], result["eq"]["enabled"]) == ("Flat", False)
