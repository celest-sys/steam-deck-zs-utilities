# Z's Utilities

Z's Utilities is a personal [Decky Loader](https://github.com/SteamDeckHomebrew/decky-loader) plugin for the Steam Deck, not listed in the Decky plugin store. It adds a left/right audio balance that Steam's volume control cannot undo. An equalizer for HDMI output comes later.

## How the balance works

The Balance section in the Quick Access Menu has a slider from full left (−100) to full right (+100). The side you move towards stays at Steam's volume, and the other side gets quieter on Android's balance curve, gain = (1 − |b|)². The label shows how much, for example "R 25% (L −5.0 dB)". Within 3 of the middle the slider counts as centered.

The plugin applies the balance as a PipeWire filter graph on the output: a gain stage that runs before the channel volumes Steam sets, so volume changes leave it alone. It acts on stereo hardware outputs only (speakers, headphone jack, Bluetooth, HDMI). Mono, surround and virtual outputs, such as an equalizer app's sink, show "Unsupported output" and stay untouched.

- **Center** sets the balance back to neutral.
- **Force apply** re-applies the balance to the current output at once.
- **Auto-correct**, on by default, re-applies the balance when an output loses it, for example after an output switch, a resume from sleep or a WirePlumber restart. Audio events trigger it, and a check every 30 seconds catches anything the events miss. When it is off, the status line reports a lost balance as "Not applied" and only the slider or Force apply restore it.
- The status line shows the output in use and the time of the last automatic re-apply. An output that is not playing shows "Waiting for audio": the plugin loads its graph only on an output that runs, because PipeWire reports the graphs on an idle output incompletely.

The balance and the auto-correct setting are saved in `~/homebrew/settings/zs-utilities/settings.json` and applied again when the plugin loads. Disabling or uninstalling the plugin returns audio to normal on every output. It removes its graph from an output that is playing and holds no other graph. Elsewhere it sets its graph to neutral, which leaves the sound unchanged, because PipeWire 1.6.8 can crash when one of two graphs on an output is removed and does not fully report the graphs on an idle output. A neutral graph goes away when the output is recreated, at the latest on reboot.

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

The backend writes one log file per start to `~/homebrew/logs/zs-utilities/`, named after the start time. Decky keeps the five newest. A healthy start logs lines like these:

```text
Z's Utilities starting as user deck (uid 1000)
Audio server: PulseAudio (on PipeWire 1.6.8)
Balance 25, auto-correct on, from settings
Default output: alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Speaker__sink (channels FL,FR, hardware)
Loaded the balance graph on alsa_output.pci-0000_04_00.5-platform-acp5x_mach.0.HiFi__Speaker__sink with L 0.5625 R 1.0000
```

If the backend cannot reach PipeWire, the second line is an error with the message from `pactl`. After that the log records each change of the default output, each graph loaded, each change of values, each graph found lost and each failure, so one log shows what the balance did during a session. The same lines also go to the Decky Loader service log, which you can follow over SSH with `journalctl -u plugin_loader -f`.

## Run the tests

The backend tests use pytest and need no PipeWire. With [uv](https://docs.astral.sh/uv/) installed, run:

```bash
uv run pytest
```

Any Python 3.11 or newer with pytest also works: `python -m pytest`. Decky Loader runs the backend on its bundled Python 3.11, so backend code must stay compatible with it.

## Where the code lives

- `main.py` is the backend entry point that Decky loads. Its methods are the calls the frontend can make.
- `py_modules/zs_utilities/` holds the backend modules. `audio_system.py` is the only code that runs audio tools (`pactl`, `pw-cli`, `pw-dump`). It starts every tool with `XDG_RUNTIME_DIR=/run/user/<uid>`, an empty `LD_LIBRARY_PATH` and the C locale, so the tool reaches the user's PipeWire, does not load Decky's bundled libraries, and prints English output.
- `controller.py` keeps the outputs in line with the wanted balance: it reacts to the panel, to audio events and to the 30-second check. `graph.py` builds the filter graph and its control values. `settings.py` saves the settings.
- `src/index.tsx` is the Quick Access Menu panel, built with `@decky/ui` and `@decky/api`.
- `decky.pyi` describes the `decky` module that Decky provides at runtime, for editors.

## License

BSD 3-Clause, inherited from the [Decky plugin template](https://github.com/SteamDeckHomebrew/decky-plugin-template). See `LICENSE`.
