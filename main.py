import os

# The loader provides the `decky` module at runtime; decky.pyi describes it.
import decky

from zs_utilities import audio_system
from zs_utilities.controller import Controller
from zs_utilities.settings import Settings


def _boot_id() -> str:
    """A new value on every boot, unchanged by Decky restarts and sleep."""
    try:
        with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as f:
            return f.read().strip()
    except OSError as e:
        decky.logger.error("Cannot read the boot ID, so the EQ will start at Flat: %s", e)
        return ""


class Plugin:
    controller: Controller | None = None

    async def get_server_name(self) -> str:
        return await audio_system.server_name()

    async def get_state(self) -> dict:
        return self._controller().state()

    async def set_balance(self, value: int) -> dict:
        return await self._controller().set_balance(value)

    async def set_auto_correct(self, on: bool) -> dict:
        return await self._controller().set_auto_correct(on)

    async def eq_set_band(self, index: int, db: float) -> dict:
        return await self._controller().eq_set_band(index, db)

    async def eq_select(self, name: str) -> dict:
        return await self._controller().eq_select(name)

    async def eq_set_enabled(self, on: bool) -> dict:
        return await self._controller().eq_set_enabled(on)

    async def eq_save(self) -> dict:
        return await self._controller().eq_save()

    async def eq_save_as(self, name: str) -> dict:
        return await self._controller().eq_save_as(name)

    async def eq_delete(self, name: str) -> dict:
        return await self._controller().eq_delete(name)

    async def force_apply(self) -> dict:
        return await self._controller().force_apply()

    def _controller(self) -> Controller:
        if self.controller is None:
            raise RuntimeError("the backend is still starting")
        return self.controller

    async def _main(self):
        decky.logger.info("Z's Utilities starting as user %s (uid %d)", decky.USER, os.getuid())
        try:
            decky.logger.info("Audio server: %s", await audio_system.server_name())
        except Exception as e:
            decky.logger.error("Cannot reach the audio server: %s", e)
        settings = Settings(os.path.join(decky.DECKY_PLUGIN_SETTINGS_DIR, "settings.json"))
        controller = Controller(audio_system.PipeWireAudio(), settings,
                                emit=lambda state: decky.emit("state", state), log=decky.logger,
                                boot_id=_boot_id())
        self.controller = controller
        await controller.start()

    async def _unload(self):
        decky.logger.info("Z's Utilities stopping")
        if self.controller is not None:
            await self.controller.stop()
