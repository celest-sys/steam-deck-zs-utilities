import os

# The loader provides the `decky` module at runtime; decky.pyi describes it.
import decky

from zs_utilities import audio_system


class Plugin:
    async def get_server_name(self) -> str:
        return await audio_system.server_name()

    async def _main(self):
        decky.logger.info("Z's Utilities starting as user %s (uid %d)", decky.USER, os.getuid())
        try:
            decky.logger.info("Audio server: %s", await audio_system.server_name())
        except Exception as e:
            decky.logger.error("Cannot reach the audio server: %s", e)

    async def _unload(self):
        decky.logger.info("Z's Utilities stopping")
