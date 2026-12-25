"""The plugin's saved settings: one JSON file in Decky's settings directory."""

import json
import os
from typing import Any


class Settings:
    def __init__(self, path: str):
        self._path = path
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            self._data: dict[str, Any] = data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            self._data = {}

    def get(self, key: str, default: Any = None) -> Any:
        return self._data.get(key, default)

    def set(self, key: str, value: Any) -> None:
        """Save at once. Writes a temporary file and renames it, so a crash never leaves half a file."""
        self._data[key] = value
        tmp = self._path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self._data, f, indent=2)
        os.replace(tmp, self._path)
