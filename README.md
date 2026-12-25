# Z's Utilities

Z's Utilities is a personal [Decky Loader](https://github.com/SteamDeckHomebrew/decky-loader) plugin for the Steam Deck, not listed in the Decky plugin store. It will add a left/right audio balance that Steam's volume control cannot undo, and later an equalizer for HDMI output. This version is the skeleton: its Quick Access Menu panel has an empty Balance section and shows the name of the audio server the backend reaches through `pactl info`.

## Install on the Deck from the latest build

Every push to `main` runs the [dev build workflow](.github/workflows/dev-build.yml) on GitHub Actions. It runs the backend tests on Python 3.11, builds the plugin zip and replaces the zip on the rolling `dev` pre-release. To install that build:

1. On the Deck, open the Quick Access Menu, go to the Decky tab and open its settings (the gear icon).
2. Under General, turn on Developer mode. A Developer page appears in the settings.
3. On the Developer page, choose "Install Plugin from URL" and enter `https://github.com/celest-sys/steam-deck-zs-utilities/releases/download/dev/zs-utilities.zip`.

"Z's Utilities" then shows up in the Decky tab. To update, install from the same URL again once the workflow has finished. The plugin runs as the `deck` user: `plugin.json` has an empty `flags` list, so Decky does not give it root.

## Build the plugin zip yourself

Build on your PC, not on the Deck: SteamOS does not ship Node.js. The build runs on x64 Linux, because the template pins Rollup's x64 Linux binary as a required dependency. It needs Node.js 16.14 or newer and `zip`. pnpm 9 runs through `npx`, so it does not need a global install. From the repository root on your PC, run:

```bash
scripts/build-zip.sh
```

The script installs the frontend dependencies from `pnpm-lock.yaml`, builds the frontend into `dist/`, and packages the plugin as `out/zs-utilities.zip`. The zip holds one `zs-utilities/` folder with `dist/`, `py_modules/`, `main.py`, `plugin.json`, `package.json`, `LICENSE` and this README.

To install a local build, copy the zip to the Deck (for example with `scp out/zs-utilities.zip deck@steamdeck:~/Downloads/` once SSH is set up on the Deck). Then choose "Install Plugin from ZIP File" on Decky's Developer page and browse to it. To rebuild only the frontend while working on it, run `npx pnpm@9.15.9 run build`.

## Logs

The backend writes one log file per start to `~/homebrew/logs/zs-utilities/`, named after the start time. Decky keeps the five newest. A healthy start logs two lines like these:

```text
Z's Utilities starting as user deck (uid 1000)
Audio server: PulseAudio (on PipeWire 1.2.7)
```

If the backend cannot reach PipeWire, the second line is an error with the message from `pactl`. The same lines also go to the Decky Loader service log, which you can follow over SSH with `journalctl -u plugin_loader -f`.

## Run the tests

The backend tests use pytest and need no PipeWire. With [uv](https://docs.astral.sh/uv/) installed, run:

```bash
uv run pytest
```

Any Python 3.11 or newer with pytest also works: `python -m pytest`. Decky Loader runs the backend on its bundled Python 3.11, so backend code must stay compatible with it.

## Where the code lives

- `main.py` is the backend entry point that Decky loads. Its methods are the calls the frontend can make.
- `py_modules/zs_utilities/` holds the backend modules. `audio_system.py` is the only code that runs audio tools such as `pactl`. It starts every tool with `XDG_RUNTIME_DIR=/run/user/<uid>`, an empty `LD_LIBRARY_PATH` and the C locale, so the tool reaches the user's PipeWire, does not load Decky's bundled libraries, and prints English output.
- `src/index.tsx` is the Quick Access Menu panel, built with `@decky/ui` and `@decky/api`.
- `decky.pyi` describes the `decky` module that Decky provides at runtime, for editors.

## License

BSD 3-Clause, inherited from the [Decky plugin template](https://github.com/SteamDeckHomebrew/decky-plugin-template). See `LICENSE`.
