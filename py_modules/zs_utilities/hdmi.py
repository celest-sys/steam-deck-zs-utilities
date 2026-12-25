"""Which outputs count as HDMI/DisplayPort (the spec's open question Q7)."""

import re
from collections.abc import Mapping

# The LCD Deck's only video output is DisplayPort over USB-C, yet ALSA names its audio
# "hdmi". With a TV on a dock, SteamOS 3.9.10 showed:
#   node.name                  alsa_output.pci-0000_04_00.1.hdmi-stereo-extra2
#   device.profile.name        hdmi-stereo-extra2
#   device.profile.description Digital Stereo (HDMI 3)
#   api.alsa.path              hdmi:0,2
# The number depends on the connector the display ends up on, so match the word only.
_HDMI = re.compile(r"hdmi|displayport", re.IGNORECASE)
_KEYS = ("node.name", "device.profile.name", "device.profile.description", "api.alsa.path")


def is_hdmi(props: Mapping[str, object]) -> bool:
    """True for an ALSA sink that plays to HDMI or DisplayPort.

    Bluetooth and virtual sinks (such as an equalizer app's sink) never count, whatever their name.
    """
    if props.get("device.api") != "alsa":
        return False
    return any(_HDMI.search(str(props.get(key, ""))) for key in _KEYS)
