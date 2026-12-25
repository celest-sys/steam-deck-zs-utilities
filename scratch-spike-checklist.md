# Spike checklist: filter-graph gain on the LCD Deck

**On hold.** Run `scratch-inventory.sh` (ticket 010) first. It only reads, and this spike gets redesigned from what it finds.

This spike checks whether a PipeWire filter graph can hold a per-channel gain on the LCD Steam Deck's outputs, which decides whether the balance plugin can be built as planned (ticket 001). `scratch-spike-filter-graph.sh` runs the automated tests first, then walks you through the manual steps below one at a time. Allow 15 to 20 minutes. The script leaves audio as it found it.

## Before you start

- Use an LCD Steam Deck, logged in as `deck`. The script needs no root and installs nothing.
- Run it over SSH from your PC while the Deck is in Game Mode. The manual steps use Steam's volume slider, the volume buttons and Steam's mono setting, and those behave as in daily use only in Game Mode. To set up SSH once: in Desktop Mode open Konsole, run `passwd` if you never set a password, then `sudo systemctl start sshd`. From the PC, `ssh deck@steamdeck` (or the Deck's IP address). Then switch the Deck back to Game Mode.
- Keep nearby what you have of: wired headphones, a Bluetooth headset or speaker, a TV or monitor with speakers over HDMI or DisplayPort. You can skip the step for anything you lack.
- Set a moderate volume. The test sound is soft pink noise, plus a quiet tone for the click test.

## Run it

```
scp scratch-spike-filter-graph.sh deck@steamdeck:
ssh deck@steamdeck
bash scratch-spike-filter-graph.sh
```

Answer each question in the terminal. Type `r` at a listening question to hear the sound again. Press Ctrl-C at any time to stop. The script removes its graphs on the way out.

## What the script does on its own

1. Prints the SteamOS, PipeWire and WirePlumber versions and the hardware model.
2. Lists every output (sink) with its id, name, channels and the properties that could identify HDMI, and marks the default. It also reports any filter graphs already present.
3. On the default output: a balance graph with left muted, then left at half volume. Then a volume change the way Steam makes one, a pause until the output goes idle, an update of the gain without reloading the graph, and a click test that compares updating with reloading.
4. A one-channel EQ chain, to see whether PipeWire applies it to both sides, then the EQ and balance together.

## Manual steps

The script prompts each step, then reads back every output, puts the test balance on the current output if it lost it or never had it, plays 3 seconds of noise and asks what you heard. During these steps the left side is turned down to about −20 dB.

| Step | What you do |
|-|-|
| M1 | Move Steam's volume slider high, down to 1–5 %, then back. Noise loops meanwhile. |
| M2 | Press the volume buttons down to near silence, then back up. |
| M3 | Plug in wired headphones and put them on. |
| M4 | Unplug the headphones. |
| M5 | Connect a Bluetooth headset or speaker. |
| M6 | Disconnect the Bluetooth device. |
| M7 | Connect a TV or monitor over HDMI or DisplayPort. |
| M8 | Disconnect it. |
| M9 | Turn on Steam's mono audio setting (under Settings > Accessibility or Settings > Audio). |
| M10 | Turn mono audio off again. |
| M11 | Let the script restart WirePlumber. Sound drops for a moment. |
| M12 | Put the Deck to sleep with the power button, wait about 15 seconds, wake it. |

## Where each open question gets its answer

| Question | Answered by |
|-|-|
| 1. Does the graph load on speakers, headphones, Bluetooth and HDMI, with the right gain? | Section 3 (default output), M3, M5, M7 |
| 2. Does it survive Steam's slider and the volume buttons? | Section 3 volume test, M1, M2 |
| 3. Which events drop it? | Section 3 idle test, M3 to M8, M11, M12, and `check` after a reboot |
| 4. How can the plugin read back what is installed? | Sections 2 and 3, from the Props and PropInfo read-back |
| 5. Can gains change in place, and does a reload click? | Section 3 in-place update and click test, section 4 EQ update |
| 6. Is a one-channel EQ chain applied to both sides? | Section 4 |
| 7. Which properties identify HDMI or DisplayPort? | Section 2 and M7 |
| 8. Does anything clear the graph on its own? | Every read-back. The script flags a graph that vanished from an output that was not recreated |
| 9. How does Steam's mono setting interact with balance? | M9, M10 |

## If something goes wrong

- **SSH drops during sleep (M12).** The script removes its graphs once it notices the connection closed, which can take a while after a sleep. Reconnect and run `bash scratch-spike-filter-graph.sh manual`, pressing `s` until you reach M12. If it drops again, do M12 from Konsole in Desktop Mode and sleep through the power menu.
- **The script says another run is still active.** Run the `kill` command it prints. The old run removes its graphs as it exits. Then start again.
- **One side stays quiet after the script ended.** Run `bash scratch-spike-filter-graph.sh cleanup`. A reboot also clears it, because PipeWire does not keep these settings.
- **You skipped M10.** Turn Steam's mono audio setting back off by hand.

## After your next reboot

Run `bash scratch-spike-filter-graph.sh check`. It changes nothing. It plays 3 seconds of noise, because PipeWire only reports an output's graphs while that output plays, and shows whether any spike graph survived the reboot.

## What to paste back

The script prints its log path at the start and the end: `~/zs-spike-<date>-<time>.log`, one file per run. Paste the log of the full run and of the `check` run. To copy them to the PC: `scp 'deck@steamdeck:zs-spike-*.log' .`
