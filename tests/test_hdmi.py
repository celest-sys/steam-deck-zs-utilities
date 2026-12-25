from zs_utilities.hdmi import is_hdmi

# Sink properties as an LCD Deck on SteamOS 3.9.10 reported them (Bluetooth address masked).
TV_ON_DOCK = {
    "device.api": "alsa",
    "node.name": "alsa_output.pci-0000_04_00.1.hdmi-stereo-extra2",
    "node.description": "Radeon High Definition Audio Controller Digital Stereo (HDMI 3)",
    "device.profile.name": "hdmi-stereo-extra2",
    "device.profile.description": "Digital Stereo (HDMI 3)",
    "api.alsa.path": "hdmi:0,2",
}
SPEAKER = {
    "device.api": "alsa",
    "node.name": "alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Speaker__sink",
    "node.description": "Audio Coprocessor Speaker",
    "device.profile.name": "HiFi: Speaker: sink",
    "device.profile.description": "Speaker",
    "api.alsa.path": "hw:acp5x,1",
}
HEADPHONE_JACK = {
    "device.api": "alsa",
    "node.name": "alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Headphones__sink",
    "node.description": "Audio Coprocessor Headphones",
    "device.profile.name": "HiFi: Headphones: sink",
    "device.profile.description": "Headphones",
    "api.alsa.path": "hw:acp5x,0",
}
BLUETOOTH = {
    "device.api": "bluez5",
    "node.name": "bluez_output.XX_XX_XX_XX_XX_XX.1",
    "node.description": "Nothing Headphone (a)",
    "api.bluez5.profile": "a2dp-sink",
}
EQUALIZER_APP = {
    "node.name": "jamesdsp_sink",
    "node.description": "JamesDSP Sink",
    "node.virtual": True,
    "factory.name": "support.null-audio-sink",
}


def test_tv_on_a_dock_is_hdmi():
    assert is_hdmi(TV_ON_DOCK)


def test_any_connector_number_is_hdmi():
    for profile in ("hdmi-stereo", "hdmi-stereo-extra1", "hdmi-stereo-extra3"):
        assert is_hdmi({"device.api": "alsa", "device.profile.name": profile})


def test_displayport_wording_is_hdmi():
    assert is_hdmi({"device.api": "alsa", "device.profile.description": "DisplayPort 1"})


def test_deck_speaker_headphones_and_bluetooth_are_not_hdmi():
    assert not is_hdmi(SPEAKER)
    assert not is_hdmi(HEADPHONE_JACK)
    assert not is_hdmi(BLUETOOTH)


def test_virtual_sink_named_after_hdmi_is_not_hdmi():
    assert not is_hdmi(EQUALIZER_APP)
    assert not is_hdmi({"node.name": "effect_input.hdmi_eq", "node.virtual": True})
