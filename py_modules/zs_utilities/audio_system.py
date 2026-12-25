"""The plugin's only gateway to the user's audio system (pactl, pw-cli, pw-dump)."""

import asyncio
import os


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


async def run_tool(*args: str, timeout: float = 10.0) -> str:
    """Run an audio tool as this user against their PipeWire and return its stdout.

    Raises RuntimeError when the tool is missing, fails or runs past `timeout` seconds.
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
    return stdout.decode(errors="replace")


async def server_name() -> str:
    """Return the sound server's name as `pactl info` reports it."""
    for line in (await run_tool("pactl", "info")).splitlines():
        key, _, value = line.partition(":")
        if key == "Server Name":
            return value.strip()
    raise RuntimeError("pactl info reported no server name")
