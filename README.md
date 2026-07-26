# Dank Island

A macOS-style Dynamic Island desktop widget for
[DankMaterialShell](https://github.com/AvengeMedia/DankMaterialShell) (DMS),
built as a native DMS "desktop" plugin (wlr-layer-shell, freely
positionable, no rebuild needed — pure QML, hot-reloadable).

It sits as a small pill at the top of the screen showing the clock and a
media/notification activity indicator, and expands into a 3-page panel with
media controls, notifications, and quick settings.

## Features

- **Compact pill** — clock (optionally with seconds) plus an activity dot
  or mini-equalizer when media is playing.
- **Hover to preview** — hovering over the pill briefly previews whatever's
  currently playing, without needing to click. Moving the mouse away
  collapses it again automatically.
- **Click to open** — opens straight to the notifications page.
- **Three swipeable pages** — swipe left/right on the header, or use the
  Left/Right arrow keys once it's focused:
  1. **Media** — album art, title/artist, transport controls, and a source
     picker if more than one MPRIS player is running.
  2. **Notifications** — a live toast stack for fresh notifications, or the
     grouped history list (per app) when opened deliberately. A row of
     power actions (Lock / Suspend / Reboot / Power Off) sits at the top
     while viewing history; Reboot and Power Off require a confirming
     second tap.
  3. **Settings** — WiFi / Bluetooth / Do Not Disturb / Night Mode toggles,
     a volume slider, a drag-to-move handle, and a button to open DMS's own
     Control Center.
- **Priority notifications** — a notification marked `urgent`/`critical`
  (e.g. a low-battery warning) gets a red accent/border, stays open until
  you dismiss it via its own ✕, and the panel refuses to collapse (click
  away, click the pill, timers) while one is still pending.
- **Workspace-switch indicator** — briefly grows the compact pill to show
  the current workspace's name (or number) whenever you switch workspaces
  on that screen (niri).
- **Fullscreen-aware** — hides itself entirely, and shrinks its reserved
  screen area to nearly nothing, whenever a fullscreen window is active on
  its screen, so it never sits on top of a game/video or blocks clicks
  underneath it.
- **Minimal dead zone** — the actual reserved click-blocking area on the
  desktop tracks the pill's real size instead of a fixed large box, only
  growing while genuinely expanded.
- **Real keyboard navigation** — arrow keys switch pages while your mouse
  is over the pill (or right after clicking it) — see **Requirements**
  below, this needs one small addition to DMS itself.

## Requirements

- DMS `>=1.2.0` (see `plugin.json`).
- **A small patch to DMS's shared plugin wrapper**, to make arrow-key page
  navigation actually receive keyboard input. DMS only exposes
  `WlrKeyboardFocus.OnDemand` to desktop-widget plugins by default, which
  niri doesn't reliably honor for a plain click on a layer-shell surface —
  in testing, focus looked granted on the QML side but real key presses
  kept going to whatever was focused before. `WlrKeyboardFocus.Exclusive`
  actually works, but wasn't exposed to plugins, so this adds an opt-in
  property for it.

  Without this patch, everything else in the plugin still works fine
  (hover preview, click to open/close, swipe navigation, quick toggles,
  power actions, notifications) — only the arrow-key shortcut for
  switching pages is affected.

  In `/usr/share/quickshell/dms/Modules/Plugins/DesktopPluginWrapper.qml`:

  1. Right after the existing `acceptsKeyboardFocus` property, add:

     ```qml
     property bool acceptsExclusiveKeyboardFocus: contentLoader.item?.acceptsExclusiveKeyboardFocus ?? false
     ```

  2. In the `WlrLayershell.keyboardFocus` block, right before the existing
     `if (root.acceptsKeyboardFocus) return WlrKeyboardFocus.OnDemand;`
     line, add:

     ```qml
     if (root.acceptsExclusiveKeyboardFocus)
         return WlrKeyboardFocus.Exclusive;
     ```

  That file is root-owned; you'll need `sudo chmod` it writable, make the
  edit, then restore permissions (`sudo chmod 644 ...`) and restart the
  shell (`systemctl --user restart dms.service`) for it to take effect.
  Since it's outside DMS's own plugin system, a DMS update may overwrite
  it and require reapplying.

## Install

```bash
mkdir -p ~/.config/DankMaterialShell/plugins/DankIsland
cp plugin.json DankIsland.qml DankIslandSettings.qml \
   ~/.config/DankMaterialShell/plugins/DankIsland/
```

Then in DMS:

1. Settings → Plugins → **Scan for Plugins**
2. Toggle **Dank Island** on
3. It auto-loads on the desktop layer (pure desktop plugins load
   automatically). Drag the move handle on the settings page to
   reposition it.

Also see **Requirements** above for the wrapper patch arrow-key navigation
needs.

## Settings

Configurable from DMS Settings → Plugins → Dank Island:

- **Accent Color** — highlight color for the activity dot and controls
- **Background Opacity**
- **Auto-collapse After** — seconds of inactivity before a fresh
  notification toast shrinks back down (manually opened panels stay open
  until closed explicitly)
- **Show Seconds** — display seconds in the clock
- **Show Notification Previews** — pop the island open when a new
  notification arrives

## Iterating on it

```bash
dms ipc call plugins reload dankIsland
```

reloads the QML without restarting the whole shell — much faster than
`dms restart` while you're tweaking colors/animations. Changes to the
wrapper patch above need a full `systemctl --user restart dms.service`
instead, since that file is loaded once at shell startup.

## Notes

- **Media info** uses Quickshell's built-in MPRIS service
  (`Quickshell.Services.Mpris`), so it should pick up anything that
  exposes an MPRIS interface (browsers, Spotify, mpv, etc.) without extra
  setup.
- Colors pull from the DMS `Theme` singleton so it automatically matches
  your Matugen/wallpaper-based theme, rather than being hardcoded.
- Workspace switching currently only reacts to niri (`NiriService`); on
  other compositors the indicator simply never triggers.
