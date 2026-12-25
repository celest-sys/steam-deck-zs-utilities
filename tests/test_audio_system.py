import asyncio
import os

import pytest

from zs_utilities import audio_system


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
