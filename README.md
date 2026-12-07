# Limpet

**Limpet is a free, open-source macOS menu-bar app that saves and restores window positions for each monitor setup.** When you plug in or unplug an external display, wake your Mac, or relaunch an app, Limpet moves your windows back to where you left them.

![Three windows are arranged across a laptop and an external monitor. Unplugging the monitor piles them onto the laptop, and Limpet moves each one back when the monitor returns.](assets/demo.svg)

It is an open-source alternative to [Stay](https://cordlessdog.com/stay/) and a free alternative to Display Maid, in a single Swift file you can read in ten minutes.

The name comes from the limpet, a sea snail that wanders off to feed and then returns to exactly the same spot on its rock.

## The problem it fixes

- macOS rearranges or resizes your windows after you disconnect an external monitor.
- Windows pile up on the wrong screen after sleep or after docking a MacBook.
- An app reopens on a different display from the one you keep it on.

Limpet remembers a separate layout for every arrangement of displays (laptop only, laptop plus one monitor, three monitors, and so on) and restores the right one automatically.

This fork adds **named configurations**: call each setup what you call it ("probook office", "home ultrawide"), and keep more than one layout for the same displays ("home ultrawide", "home ultrawide meeting").

## Features

- Saves window positions and sizes automatically, separately for every display arrangement. There is nothing to set up.
- Name each saved layout, and keep several named configurations for the same displays.
- Restore automatically when displays are connected, disconnected or rearranged.
- Restore an app's windows when that app launches.
- Restore after wake from sleep when the displays changed while asleep.
- Lives in the menu bar; no Dock icon.
- No network access, no analytics, no account. Layouts stay in a JSON file on your Mac.
- Uses only the public macOS Accessibility API.

## Install

Requires macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/mj-probook/limpet.git
cd limpet
./build.sh
cp -R build/Limpet.app /Applications/
open /Applications/Limpet.app
```

Then allow it to move windows:

1. macOS shows an Accessibility prompt on first launch. Choose **Open System Settings**.
2. Under **Privacy & Security → Accessibility**, switch **Limpet** on.

There is no prebuilt download yet, so building from source is the only way to install. If `build.sh` finds no Apple Development certificate it signs ad hoc, and macOS then asks for the Accessibility permission again after each rebuild.

## Use

Launch Limpet and allow Accessibility. That is all.

Limpet records where your windows are every ten seconds, separately for each monitor setup, and puts them back whenever that setup returns. The first time it sees a new setup it simply starts recording.

The menu-bar icon also has:

- **Save Window Positions** and **Restore Window Positions**, to do either on demand.
- **Save Automatically**, to switch the recording off and keep only the layouts you save by hand.
- **Open at Login**, to keep Limpet running after a restart.

### Named configurations

A configuration is a saved layout with a name. It belongs to the display arrangement it was saved on, and each arrangement has one configuration in use: the one Limpet saves into and restores from. Its name is the first line of the menu.

- The first time Limpet sees a display arrangement it starts a configuration named after the display sizes, for example "5120 × 2160". Choose **Rename “…”…** to call it "home ultrawide".
- **New Configuration…** saves where your windows are now under a new name, for the displays connected now, and puts it in use.
- The menu lists every configuration saved on the displays connected now, with a tick beside the one in use. Choose another to switch: the one you leave keeps your windows as they are, and the one you chose is restored.
- When the displays change, Limpet restores the configuration that was last in use on the new arrangement.
- **Delete “…”…** removes the configuration in use. If it was the only one for these displays and Save Automatically is on, Limpet starts a fresh one from where your windows are.
- **Other Display Setups** lists configurations saved on displays that are not connected now. They can be renamed and deleted from there, and used once their displays are back.

## How it works

- A display arrangement is identified by each display's vendor, model, serial number and bounds.
- For every app, Limpet records each window's frame, title, subrole, document and the roles of its top-level accessibility children.
- On restore, live windows are matched to saved ones by a score over those fields, so a window is still recognised after its title changes.
- Each matched window is positioned, sized, then positioned again, which avoids the size being clamped by the display it started on.
- Automatic saving pauses during a display change, around sleep and wake, and while a launching app's windows are being restored, so a layout is never overwritten by the mess it is about to fix.

Files Limpet writes:

| File | Purpose |
| --- | --- |
| `~/Library/Application Support/Limpet/layouts.json` | The named configurations, and which one is in use for each display arrangement |
| `~/Library/Application Support/Limpet/layouts.previous.json` | The layouts file before the last manual save, new configuration or delete |
| `~/Library/Application Support/Limpet/layouts.unnamed.json` | The layouts file from before configurations had names, kept once when Limpet first converts it |
| `~/Library/Logs/Limpet.log` | What was saved and restored, and when |

## Command line

The same binary runs one-off commands, which is handy for scripts and for checking what Limpet would do:

```sh
/Applications/Limpet.app/Contents/MacOS/Limpet --status
/Applications/Limpet.app/Contents/MacOS/Limpet --store
/Applications/Limpet.app/Contents/MacOS/Limpet --restore --dry-run
/Applications/Limpet.app/Contents/MacOS/Limpet --restore
```

Add `--only <bundle id>` to save or restore a single app, for example `--store --only com.apple.Safari`.

Named configurations from the command line:

```sh
Limpet --configs                                  # list every configuration
Limpet --store --config "home ultrawide meeting"  # save into it, creating it if new
Limpet --restore --config "home ultrawide"        # switch to it and restore
Limpet --rename "5120 × 2160" "home ultrawide"
Limpet --delete "home ultrawide meeting"
```

`--config` only accepts a configuration saved on the displays connected now. Set `LIMPET_DIR` to a folder to keep the layouts file somewhere else, which is useful for trying commands without touching your real configurations.

These use the Accessibility permission of the terminal you run them from.

## Licence

MIT. See [LICENSE](LICENSE).

Limpet is an independent project. It is not affiliated with or endorsed by Cordless Dog, the makers of Stay, or by the makers of Display Maid.

---

*Keywords: restore window positions on Mac, save window layout macOS, windows move after disconnecting external monitor, windows rearranged after sleep, multi-monitor window manager, remember window position per display, open-source Stay alternative, Stay for Mac alternative, free Display Maid alternative.*
