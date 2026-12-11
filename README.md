# rillwm

A River 0.4+ Wayland window manager written in Zig.

rillwm is the Zig successor to [xrwm](https://github.com/xifan2333/xrwm): 32-bit tag bitmasks, dynamic tiling, and composable CLI configuration, rebuilt around a single source of truth for per-Output state.

Not to be confused with `zwm` (an X11 window manager).

## Status

Pre-alpha. Milestone M0: bind `river_window_manager_v1` (v6) via zig-wayland and receive Output events. Compiles; not yet exercised against a running River.

## Build

Requires Zig 0.17.1, wayland and wayland-protocols (found via pkg-config).

```sh
zig build
```

## Design

See `GLOSSARY.md`. The Output lifecycle terms (Parked State, Output Assignment, Output Successor, Reachability Invariant, Manual Output Placement) are the core design decisions. The glossary is still inherited from xrwm and will be rewritten as rillwm diverges.
