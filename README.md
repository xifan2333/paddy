# paddy

Paddy is a Wayland window manager for River 0.4+ written in Zig. Each output has its own tag selection, layout and focus history. Start it with `river -c paddy`. Paddy runs `~/.config/paddy/init` if the file is executable.

## Build and test

Use Zig 0.17.1, Wayland, wayland-protocols, libxkbcommon and pkg-config.

```sh
zig build test
zig build -Doptimize=ReleaseSafe
```

The binaries are in `zig-out/bin/`. The CLI talks to the Paddy process running on the current Wayland display. Start the new window manager in a fresh River session to use changes to its IPC or workspace handling.

## Native workspaces

When River advertises `river_workspace_manager_v1`, Paddy publishes one group per output. Each group has workspaces `1` through `9` in numeric order. Activating a workspace selects that tag on its own output. Empty tags are hidden unless active or urgent. A pinned window on all 32 tags does not by itself mark every workspace occupied.

Waybar can display the groups through River’s `ext_workspace_manager_v1`. For example, add `ext/workspaces` to the bar’s modules and configure it as follows.

```json
{
  "ext/workspaces": {
    "format": "{name}",
    "all-outputs": false,
    "ignore-hidden": true,
    "on-click": "activate"
  }
}
```

River 0.5.2 lacks these globals. On older compositors Paddy still manages tags and provides IPC.

## Outputs and IPC

Tag arguments are 32-bit masks. For example, `4` selects tag 3 and `5` selects tags 1 and 3. Replace `HDMI-A-1` with a name from `paddy status`.

```sh
paddy status
paddy --output HDMI-A-1 subscribe
paddy --output HDMI-A-1 set-focused-tags 4
paddy --output HDMI-A-1 list-windows
paddy focus-output next
paddy send-to-output previous
paddy send-to-output --no-follow --keep-tags HDMI-A-1
```

`status` returns a snapshot with `focused_output` and `outputs[]`. `subscribe` streams the initial snapshot and changes as newline-delimited JSON. With `--output` or `-o`, both return a single output and report `connected: false` when it disappears. Scoped window commands use the selected output’s focus history. `list-windows` includes hidden windows, visibility and global geometry.

`send-to-output` accepts `next`, `previous`, `prev` or a connector name. By default an ordinary window adopts the destination’s active tags and keyboard focus follows it. `--no-follow` leaves focus behind. `--keep-tags` preserves the window’s tags, which can leave it hidden on the destination. Cursor movement follows `set-cursor-warp`.
