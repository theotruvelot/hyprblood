# hyprblood

> [!WARNING]
> **This project is vibecoded.** Nearly all of it was written by an AI agent (Claude Code), so don't assume a human has checked every line. It needs the Accessibility permission, which lets it move your windows and see your keyboard: read the code first if that worries you, expect bugs, and use it at your own risk.

A tiling window manager for macOS, after Hyprland, written in [Blood](https://github.com/anomalyco/blood). SIP stays on.

**The interface is in French only for now.**

```sh
./install.sh           # build, install in ~/Applications and start
./install.sh --login   # the same, and start again at every login
./install.sh --uninstall
```

On first launch, a window helps you give the Accessibility permission. hyprblood starts as soon as that is done, tiles your open windows, then shows a tutorial of five moves that goes on as you make them. To see it again: hyprblood's menu > Revoir le tutoriel, or `hyprblood dispatch tutorial`.

## Shortcuts

**Hypr = Caps Lock**, held. Two quick taps give the real Caps Lock.

| Keys | What they do |
|---|---|
| Hypr + arrows | Go to another window, or display |
| Hypr + Shift + arrows | Swap the window, or send it to the other display |
| Hypr + Ctrl + arrows | Resize: the edge between two windows goes the way of the arrow |
| Hypr + 1…9, 0 | Go to workspace 1 to 10 (no Shift, even on AZERTY) |
| Hypr + Shift + 1…9, 0 | Send the window there |
| Hypr + Option + ← → | Previous, next existing workspace |
| Hypr + P | Back to the workspace before |
| Hypr + Tab | Next window |
| Hypr + Z, Hypr + Shift + Z | Undo the last move, resize or send; redo it |
| Hypr + F / M | Full screen / maximise |
| Hypr + T / J | Float / turn the split |
| Hypr + S, Hypr + Shift + S | Show the scratchpad, put the window in it |
| Hypr + Return / E | Terminal / Finder |
| Hypr + Q | Close the window |
| Hypr + K | Every shortcut |
| Hypr + Shift + R / Q | Reload the settings / quit |

With the mouse: dropping a window on another swaps them, and pulling an edge resizes the split.

## Settings

In `~/.config/hyprblood/hyprblood.conf`, with Hyprland's syntax (`bind`, `binde`, `windowrule`, `exec-once`, `$variables`). `hyprblood check` reports mistakes, and a wrong line doesn't stop the others from working.

From a script: `~/Applications/Hyprblood.app/Contents/MacOS/hyprblood dispatch workspace 2`. `exec` is refused there, because any app can send these commands.

## Good to know

- **Caps Lock** has to stay on "Caps Lock" in System Settings > Keyboard > Modifier Keys. hyprblood maps it to F18 while it runs, then gives it back. Don't turn on Raycast's Hyper Key on Caps Lock at the same time.
- **In a password field**, macOS hides the keyboard from apps: shortcuts stop while you type.
- **Workspaces are hyprblood's own**, not the Spaces of macOS. Keep a single Space per display. Hidden windows are parked in a corner, where a dot stays visible.
- **After a crash**, a guard process brings windows and Caps Lock back. By hand: `hyprblood rescue`.
- **After a rebuild**, macOS asks for the permission again (the Autoriser button first removes the old entry, which no longer works), unless you have a certificate: `HYPRBLOOD_SIGN="…" ./install.sh`.
- **No animations**: macOS has no way to make smooth ones on other apps' windows without turning SIP off.
- **Minimum sizes are learnt.** When an app refuses its tile, its neighbours make room after a moment. Sizes are remembered from one run to the next. When windows don't fit together, they stack: only one shows, large, and Hypr + arrow goes to the next. The menu tells: `2+1` means that a window is hidden on workspace 2.
- **The layout is remembered** in `~/Library/Application Support/hyprblood/layout`: names of apps, sizes and hashes of titles, never the titles. After the Mac restarts, windows that open in the first 2 minutes take their place back. To start afresh, quit hyprblood and delete that file.
- The log is in `~/Library/Logs/hyprblood.log`.

## Code

| File | Role |
|---|---|
| `tree.blood` | Dwindle layout |
| `world.blood` | Displays, workspaces, focus |
| `history.blood` | Undo and redo |
| `memory.blood` | Layout saved between two runs |
| `tour.blood` | Steps of the tutorial |
| `config.blood` | Reading the settings |
| `app.blood` | Ties these rules to the events of macOS |
| `mac/shim.m` | Accessibility, keyboard, border (Objective-C) |
| `sim/` | A scripted pretend macOS, to test the whole program without touching your windows |

```sh
blood test && sim/run.sh
```

Blood is in pre-alpha: `package.blood` pins version 0.0.25.
