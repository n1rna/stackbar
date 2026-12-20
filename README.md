# StackBar

A tiny macOS overlay for [AeroSpace](https://github.com/nikitabobko/AeroSpace). Hold **⌥** and a Liquid Glass strip appears in the top-left corner. It lists the windows of the focused workspace **in AeroSpace's stack order** and highlights the focused one. A glass bubble slides along as focus moves.

Accordion layouts stack windows on top of each other, which makes it easy to lose track of what's in the stack and where. StackBar shows you.

- Hold ⌥ for about 0.15 s to show it, and let go to hide it. Quick ⌥ shortcuts don't make it flash, and while hidden it never blocks clicks.
- Click a window name to focus it, or jump with hotkeys (see below).
- Shows only for stacked (accordion) workspaces with 2 or more windows.
- Needs no Accessibility, Input Monitoring or Screen Recording permission.

Requires macOS 26 (Liquid Glass), AeroSpace 0.21+ (for `aerospace subscribe`), and the Xcode command line tools (`swiftc`).

## Install

```sh
git clone git@github.com:n1rna/stackbar.git
cd stackbar
./install.sh
```

This builds `~/.local/bin/stackbar` and installs a LaunchAgent (`~/Library/LaunchAgents/dev.stackbar.plist`) that starts it at login and restarts it if it crashes. Run `./install.sh` again after changing the code, or run `./install.sh uninstall` to remove it.

Daemon flags (install with `STACKBAR_ARGS=--pinned ./install.sh`):

| Flag | Effect |
|---|---|
| `--pinned` | Always visible, not only while ⌥ is held |
| `--always` | Also show for tiles layouts, not only accordion |

## AeroSpace bindings

Add to `[mode.main.binding]` in `~/.aerospace.toml`:

```toml
alt-ctrl-1 = 'exec-and-forget ~/.local/bin/stackbar focus 1'
alt-ctrl-2 = 'exec-and-forget ~/.local/bin/stackbar focus 2'
alt-ctrl-3 = 'exec-and-forget ~/.local/bin/stackbar focus 3'
alt-ctrl-4 = 'exec-and-forget ~/.local/bin/stackbar focus 4'
alt-ctrl-5 = 'exec-and-forget ~/.local/bin/stackbar focus 5'
alt-ctrl-6 = 'exec-and-forget ~/.local/bin/stackbar focus 6'
alt-ctrl-7 = 'exec-and-forget ~/.local/bin/stackbar focus 7'
alt-ctrl-8 = 'exec-and-forget ~/.local/bin/stackbar focus 8'
alt-ctrl-9 = 'exec-and-forget ~/.local/bin/stackbar focus 9'
alt-ctrl-h = 'exec-and-forget ~/.local/bin/stackbar prev'
alt-ctrl-l = 'exec-and-forget ~/.local/bin/stackbar next'
```

## How the order is tracked

AeroSpace's CLI never reveals the tree order: `list-windows` always sorts by app name, and the window positions in an accordion are ambiguous. So StackBar replays AeroSpace's own placement rules (from its source, v0.21.3) on the `aerospace subscribe` event stream:

| Event | Effect on the order |
|---|---|
| New window, or window switched back from floating | Inserted right after the workspace's most recently used window, then becomes most recently used |
| `move-node-to-workspace` (incl. `on-window-detected` routing) | Appended to the end of the target workspace |
| `move left/right` bound to a key (matching orientation) | Swaps with its neighbour; at the edge it becomes first or last |
| `move up/down` in a horizontal stack | Becomes first or last |
| Focus | Only updates "most recently used", never the order |

On top of that, it corrects itself from the accordion frames. AeroSpace pads the first window, the last window and the focused window's two neighbours differently, so their positions reveal where they sit. This also fills in the order at startup, which no event provides. The tracked order is saved in `~/Library/Application Support/StackBar/state.json`, so it survives restarts.

Changes made by running `aerospace move` from a script, rather than from a key binding, emit no event. The frame check corrects those for the windows it can place.

## Debugging

```sh
stackbar dump     # print the tracked order of every workspace
stackbar verify   # compare with AeroSpace's real order (briefly cycles focus, so it flickers)
```
