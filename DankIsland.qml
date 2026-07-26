import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Wayland
import Quickshell.Services.Mpris
import Quickshell.Services.Notifications
import qs.Common
import qs.Services
import qs.Modules.Plugins
import qs.Modules.ControlCenter.Widgets
import qs.Widgets

// Dank Island — a Dynamic Island style desktop widget.
//
// The DesktopPluginComponent gives us a fixed bounding box on the desktop
// layer (sized for the *expanded* state). Inside that box we animate a
// pill Rectangle between a small "compact" size and a larger "expanded"
// size, anchored to the top-center. This mimics the island growing out
// of a notch without needing the outer container to resize itself.
DesktopPluginComponent {
    id: root

    // These are just the floor/initial-default — the widget's actual
    // reserved window is kept in sync with its real current footprint (see
    // _syncWindowSize below) so the desktop-widget system's window, which
    // captures all mouse input across its whole box regardless of what's
    // actually drawn there, isn't reserving hundreds of idle pixels over
    // other windows/apps most of the time.
    minWidth: 170
    minHeight: 56
    widgetWidth: 170
    widgetHeight: 56

    // Read by DesktopPluginWrapper to decide whether to request real
    // keyboard focus (WlrKeyboardFocus.Exclusive) for our window. OnDemand
    // was tried first (a plugin-only, no-wrapper-changes option) but proved
    // unreliable on niri: it makes a surface merely *eligible* for focus,
    // and in testing the compositor just never actually granted it from a
    // plain click — activeFocus went true on our own QML side, but real key
    // events kept going to whatever was focused before, and arrow-key nav
    // silently never worked. Exclusive actually grabs real keyboard input,
    // at the cost of taking ALL of it while active — this required editing
    // the shared DesktopPluginWrapper.qml (see acceptsExclusiveKeyboardFocus
    // there) since only OnDemand was previously exposed to plugins.
    //
    // Tied to pillHover.hovered (the mouse is actually over the pill right
    // now), not just expanded — expanded also becomes true when a
    // notification auto-pops the panel open with the mouse nowhere near it,
    // and grabbing ALL keyboard input system-wide just because a
    // notification arrived (stealing keystrokes mid-sentence in whatever
    // app you're actually typing in) is exactly the kind of surprise this
    // must never cause. Only mousing over the pill, or clicking it (which
    // requires the mouse to already be over it), requests real focus.
    // Moving the mouse away releases it again even if the panel is still
    // visually open, letting the compositor hand focus back to whatever
    // was focused before on its own — a client has no way to explicitly
    // focus a DIFFERENT app's window itself.
    readonly property bool _wantsKeyboardFocus: root.expanded && pillHover.hovered
    property bool acceptsExclusiveKeyboardFocus: _wantsKeyboardFocus
    on_WantsKeyboardFocusChanged: {
        if (_wantsKeyboardFocus)
            focusGrabTimer.restart()
    }

    property color accentColor: pluginData.accentColor ?? Theme.primary
    property real bgOpacity: (pluginData.backgroundOpacity ?? 90) / 100
    property int autoCollapseMs: (pluginData.autoCollapseSeconds ?? 4) * 1000
    property bool showSeconds: pluginData.showSeconds ?? false
    property bool notificationsEnabled: pluginData.notificationsEnabled ?? true

    property bool expanded: false
    // A real expand (click, hover-preview) taking over always wins over the
    // workspace OSD, which never sets expanded itself — see
    // _showWorkspaceOsd/_targetPillHeight. Covers every path that can set
    // expanded true in one place rather than repeating this in each of them.
    onExpandedChanged: {
        if (expanded && _workspaceOsdActive) {
            _workspaceOsdActive = false
            workspaceOsdTimer.stop()
        }
    }

    // Left/right arrow keys as an alternative to swiping the header (see
    // headerSwipeArea) for flipping between pages — only live while
    // expanded, and only once acceptsExclusiveKeyboardFocus above has
    // actually gotten us focus.
    Keys.onPressed: event => {
        if (!root.expanded)
            return
        if (event.key === Qt.Key_Right && root.currentPage < 2) {
            root.currentPage += 1
            event.accepted = true
        } else if (event.key === Qt.Key_Left && root.currentPage > 0) {
            root.currentPage -= 1
            event.accepted = true
        }
    }

    // Which page the expanded pill is showing: 0 = media player, 1 =
    // notifications (toast/history), 2 = the settings panel (quick toggles
    // + move handle). Swiped between via the header row (headerSwipeArea)
    // or the arrow keys above.
    property int currentPage: 0

    // Which MPRIS player to show, by dbusName — "" means "no explicit
    // choice, just use whatever's first" (the old behavior). Falls back to
    // the same auto-pick if the chosen one disappears (closed, unplugged,
    // etc.) rather than going blank.
    property string _selectedPlayerId: ""
    readonly property var player: {
        const list = Mpris.players.values
        if (root._selectedPlayerId) {
            for (const p of list) {
                if (p && p.dbusName === root._selectedPlayerId)
                    return p
            }
        }
        return list.length > 0 ? list[0] : null
    }
    // Every other currently-running player besides the one being shown —
    // these are what the source dropdown (see sourceButton/sourceMenu) offers.
    readonly property var otherPlayers: Mpris.players.values.filter(p => p && p !== root.player)

    function _looksLikeSpotify(p) {
        if (!p)
            return false
        const de = (p.desktopEntry || "").toLowerCase()
        const id = (p.identity || "").toLowerCase()
        return de.includes("spotify") || id.includes("spotify")
    }

    readonly property bool _spotifyRunning: Mpris.players.values.some(p => root._looksLikeSpotify(p))

    // Everything the source dropdown offers: every running player, plus a
    // launcher entry for Spotify specifically if it isn't one of them
    // already — clicking that launches it rather than switching, since
    // there's nothing running yet to switch to.
    readonly property var sourceMenuEntries: {
        const all = Mpris.players.values.slice()
        if (!root._spotifyRunning)
            all.push({
                "isLauncher": true,
                "identity": "Spotify",
                "desktopEntry": "spotify"
            })
        return all
    }

    // Whether the switcher (sourceButton) has anything worth offering at
    // all — another real player, or Spotify to launch.
    readonly property bool hasSwitchableSources: otherPlayers.length > 0 || !_spotifyRunning

    // Whether an in-flight click on "launch Spotify" is waiting for it to
    // actually register an MPRIS player, so it can be adopted the moment it
    // does instead of leaving the current source showing.
    property bool _pendingSpotifySelect: false

    // Whether the source-picker dropdown (opened from sourceButton, next to
    // the track title) is currently open.
    property bool sourceMenuOpen: false

    function selectPlayer(dbusName) {
        root._selectedPlayerId = dbusName
        root._pendingSpotifySelect = false
    }

    function launchSpotify() {
        const entry = DesktopEntries.heuristicLookup("spotify")
        if (entry) {
            SessionService.launchDesktopEntry(entry)
            root._pendingSpotifySelect = true
        }
    }

    // Opens DMS's own Control Center popout. Doesn't attempt to position it
    // relative to the island specifically — mapToItem(null, ...) only gives
    // coordinates within our own window, not the screen, and this plugin
    // has no reference to that window's own on-screen offset — so it just
    // opens wherever it was last shown (typically near the bar), same as
    // triggering it from anywhere else DMS offers it.
    function openControlCenter() {
        const loader = PopoutService.controlCenterLoader
        if (!loader)
            return
        loader.active = true
        if (loader.item)
            loader.item.toggle()
    }

    // Opens DMS's own Process List modal (sortable by CPU/RAM, kill/force
    // kill, PID visible) rather than reimplementing a scaled-down version
    // of it here — same reasoning as reusing AudioSliderRow for the volume
    // slider elsewhere in this file.
    function openProcessList() {
        PopoutService.showProcessListModal()
    }

    // Adopts Spotify as the shown player the moment it registers an MPRIS
    // session after being launched from the dropdown — otherwise you'd have
    // to notice it appeared and switch to it manually.
    Connections {
        target: Mpris.players
        function onValuesChanged() {
            if (!root._pendingSpotifySelect)
                return
            const spotify = Mpris.players.values.find(p => root._looksLikeSpotify(p))
            if (spotify)
                root.selectPlayer(spotify.dbusName)
        }
    }

    // True once a fresh notification arrives while the island is already
    // deliberately open (history or hover-media) — it then surfaces in the
    // small secondary popup below the pill (see secondaryToast) instead of
    // taking over the main pill's content, so it doesn't interrupt whatever
    // the user was already looking at.
    property bool _toastInSecondary: false

    // True whenever the main pill's own content area is currently showing
    // the toast stack — the single thing every other "what's the main pill
    // showing" property needs to exclude.
    readonly property bool mainPillShowsToast: toastQueue.length > 0 && !historyMode && !_toastInSecondary

    // The media page (page 0) has an actual player to show — it gets a
    // wider, taller pill than the notifications/settings pages since it's
    // meant to be the prominent, glanceable one (this is what hovering
    // reveals). Toast/history no longer factor in here: those live on their
    // own page (1) now, entirely separate from media.
    readonly property bool showingMedia: currentPage === 0 && player !== null

    // Populated automatically by DesktopPluginWrapper (it binds any `screen`
    // property we declare) — needed so the click-outside backdrop below can
    // size itself to the actual monitor rather than guessing.
    property var screen: null

    // CompositorService.connectedFrameBlockedOnScreen is the same reactive
    // (cached, signal-driven — not a one-off poll) check DMS's own
    // "connected frame" chrome uses to know when a fullscreen window (or, on
    // Hyprland, a visible special workspace) should suppress overlay chrome
    // on a given screen. Reused here for the same reason: an island sitting
    // on top of a fullscreen video/game, still reserving click-blocking
    // space at the top of the screen, is exactly the kind of intrusive
    // overlay that check exists to suppress.
    readonly property bool _fullscreenActive: root.screen ? CompositorService.connectedFrameBlockedOnScreen(root.screen) : false

    // Separate from _fullscreenActive itself: islandRoot hides off this
    // instead (see its visible binding) so that exiting fullscreen doesn't
    // reveal it immediately. _fullscreenActive flipping false starts the
    // window's restore-resize (see _syncWindowSize), but that's debounced
    // and needs a real Wayland round-trip to actually land — revealing
    // content right away showed the compact pill rendered correctly-sized
    // for a moment inside a window still stuck at 2x2, then visibly
    // snapping into place once the resize caught up, i.e. exactly the same
    // flash/jump problem solved elsewhere in this file for ordinary
    // expand/collapse. Cleared inside growRevealTimer instead — that timer
    // already exists specifically to fire once a resize should have landed.
    property bool _fullscreenHidden: false
    on_FullscreenActiveChanged: {
        if (_fullscreenActive) {
            if (root.expanded)
                root.collapseAll(true)
            root._fullscreenHidden = true
        }
        windowSizeSyncTimer.restart()
    }

    // --- Workspace-switch OSD ---
    // Briefly expands to show which workspace just became active on this
    // island's own screen, then auto-collapses — modeled on the same
    // auto-popup/auto-collapse pattern as a fresh notification toast, just
    // triggered by NiriService instead of NotificationService. Workspaces
    // are per-output in niri, so this is filtered to root.screen specifically
    // (via its display name, same as everywhere else in this file that talks
    // to SettingsData about a screen) rather than whatever's globally
    // focused — the island shouldn't react to workspace switches happening
    // on a completely different monitor.
    readonly property string _screenName: root.screen ? SettingsData.getScreenDisplayName(root.screen) : ""
    readonly property var _screenWorkspaces: {
        const list = NiriService.allWorkspaces.filter(w => w.output === root._screenName)
        list.sort((a, b) => a.idx - b.idx)
        return list
    }
    readonly property int _activeWorkspaceIdx: {
        const w = root._screenWorkspaces.find(w => w.is_active)
        return w ? w.idx : -1
    }
    // Tracks the previous value across changes so a genuine switch (both
    // old and new valid, and different) can be told apart from
    // NiriService's workspace list simply populating asynchronously after
    // this component loads (-1 -> some real index isn't a "switch" — it's
    // just startup, and would otherwise pop the OSD open the moment the
    // island first appears).
    property int _lastWorkspaceIdx: -1
    on_ActiveWorkspaceIdxChanged: {
        const prev = root._lastWorkspaceIdx
        root._lastWorkspaceIdx = root._activeWorkspaceIdx
        if (prev < 0 || root._activeWorkspaceIdx < 0 || prev === root._activeWorkspaceIdx)
            return
        root._showWorkspaceOsd()
    }

    // Deliberately never touches root.expanded at all — see
    // _targetPillHeight's comment on why.
    property bool _workspaceOsdActive: false

    function _showWorkspaceOsd() {
        // Don't interrupt a panel already open for some other deliberate
        // reason (clicked open, hover-previewing media). Since this never
        // sets root.expanded itself, root.expanded being true always means
        // something else claimed it — a rapid second workspace switch while
        // the OSD is already showing has root.expanded still false, so it
        // isn't blocked here, just restarts the timer below.
        if (root.expanded)
            return
        root._workspaceOsdActive = true
        workspaceOsdTimer.restart()
    }

    Timer {
        id: workspaceOsdTimer
        interval: 1500
        repeat: false
        onTriggered: root._workspaceOsdActive = false
    }

    // Keeps the desktop-widget system's reserved window sized to what's
    // actually being drawn (islandRoot's true bounding box, via
    // childrenRect) instead of a permanently-large fixed box — that window
    // captures mouse input across its whole rectangle regardless of content,
    // so an oversized idle box blocks clicks to whatever's underneath it on
    // the desktop.
    property real _lastSyncedWindowW: -1
    property real _lastSyncedWindowH: -1

    // The reserved window's width is normally a fixed constant (see
    // _fixedWindowWidth below) rather than something dynamically resized
    // like height is — see the comment there for why. _lastSyncedWindowW
    // exists only so _applyWindowResize can also shrink it down for
    // _fullscreenActive above (and restore it after), without that being a
    // routine, frequent resize the way height's is.
    readonly property real _fixedWindowWidth: 400

    // The pill's own target size, duplicated from its width/height bindings
    // below rather than read off pill.width/height directly — those animate
    // over 260ms (Behavior), and reading the mid-animation value here meant
    // the actual window resize (which those bindings don't drive; only
    // settings.json does, see _syncWindowSize) lagged behind the content by
    // a full animation-plus-debounce, clipping/glitching every transition.
    // Computing the end state directly instead lets the window resize
    // immediately, with the pill's own animation catching up inside it.
    // Compact widens 150 -> 195 only while the low-battery warning (see
    // compactRow) is actually showing, rather than being permanently wider
    // to make room for something that's usually hidden.
    readonly property real _targetPillWidth: !expanded ? (BatteryService.isLowBattery ? 195 : 150) : (showingMedia ? 360 : 320)
    readonly property real _targetPillHeight: {
        if (!expanded)
            // Workspace OSD grows the compact pill a bit taller (see the
            // workspace-name Text next to the compact dot+time row below)
            // rather than going through the real expanded state at all —
            // deliberately so it never requests keyboard focus (that's tied
            // to root.expanded, see acceptsExclusiveKeyboardFocus above) and
            // doesn't disturb whatever the compact pill would otherwise be
            // showing/doing.
            return _workspaceOsdActive ? 58 : 36
        // 0 = media, 1 = notifications, 2 = settings — see currentPage.
        // Notifications' cap bumped 230 -> 300 to fit the power actions row
        // now at the top of that page instead of settings.
        const cap = currentPage === 0 ? 280 : (currentPage === 2 ? 260 : 300)
        return Math.min(cap, Math.max(90, expandedColumn.implicitHeight + Theme.spacingM * 2))
    }

    // What the pill actually renders at (with its own Behavior, see pill's
    // width/height below) — deliberately NOT the same binding as
    // _targetPillWidth/Height above, which drive the actual window height
    // immediately (see _syncWindowSize). These two instead only start
    // moving towards the target a short beat later (growRevealTimer), so
    // the content never starts visibly growing before the real window has
    // had a chance to actually resize to fit it.
    property real _revealedPillWidth: _targetPillWidth
    property real _revealedPillHeight: _targetPillHeight

    // childrenRect was the first approach here, but it unions ALL children's
    // geometry regardless of visible — sourceMenu and secondaryToast sit at
    // their last (or default, if never yet opened) x/y/width/height even
    // while invisible, which polluted the result. Computed explicitly
    // instead, only counting each overlay's extent when it's actually shown.
    // Width isn't included here any more (see _fixedWindowWidth) —
    // sourceMenu.x is clamped to sourceMenu.width <= islandRoot.width (see
    // sourceButtonArea's onClicked), so it can never need more width than
    // the pill's own widest state already accounts for.
    readonly property real neededWindowHeight: {
        let h = _targetPillHeight
        // secondaryToast anchors to pill.bottom, which is also the animated
        // value — same reasoning as above, so its own target height is
        // added against _targetPillHeight rather than reading secondaryToast.y.
        if (secondaryToast.visible)
            h = Math.max(h, _targetPillHeight + Theme.spacingS + secondaryToast.height)
        // sourceMenu's x/y, unlike the two above, are a one-off calculation
        // made at the moment it's opened (see sourceButtonArea's onClicked),
        // not a continuously-animated binding, so reading them directly here
        // is fine.
        if (sourceMenu.visible)
            h = Math.max(h, sourceMenu.y + sourceMenu.height)
        return h
    }
    onNeededWindowHeightChanged: windowSizeSyncTimer.restart()

    // The real reserved window only ever needs to be *at least* as tall as
    // whatever's currently visible — an oversized window around shorter
    // content is just invisible transparent space, never a problem. So on
    // every size change, it immediately grows to cover both the old and new
    // target (never shrinks yet), the pill starts animating towards the new
    // target a short beat later (once the real resize should have landed —
    // growRevealTimer), and only once that content animation should have
    // finished does the window actually shrink down to match
    // (shrinkSettleTimer). This way the window is never shorter than the
    // pill's actual current rendered height at any point, in either
    // direction, so nothing is ever clipped — and nothing needs to
    // hide/fade to hide a race, since there never is one.
    //
    // Width used to get this same treatment (plus an X-recentering
    // calculation on every resize, to keep the pill centered as its width
    // changed) but that recentering was fundamentally unreliable: the
    // window's x+width update instantly while the pill's own rendered
    // width lags on purpose (see _revealedPillWidth), so by the time the
    // pill's width actually caught up, the window had already been
    // recentered around where the pill was ABOUT to be — the pill (centered
    // *within* the window) visibly jumped sideways to match, then grew from
    // there. No amount of adjusting *how* the center was computed fixed
    // this, because the fundamental problem is the window's x moving at all
    // while content lags behind. Width is now a fixed constant (see
    // _fixedWindowWidth) precisely so x never needs to move, ever — the
    // pill's own width can still freely grow/shrink centered *within* that
    // constant-width window with zero risk of the window itself jumping.
    property real _pendingTargetH: 0

    Timer {
        id: growRevealTimer
        interval: 50
        repeat: false
        onTriggered: {
            root._revealedPillWidth = root._targetPillWidth
            root._revealedPillHeight = root._targetPillHeight
            // See _fullscreenHidden above — harmless no-op if it's already
            // false (the vast majority of the time, i.e. every resize that
            // isn't a fullscreen restore).
            root._fullscreenHidden = false
        }
    }

    Timer {
        id: shrinkSettleTimer
        // A little longer than the pill's own 260ms width/height Behavior,
        // so the window doesn't shrink out from under content still
        // mid-shrink.
        interval: 300
        repeat: false
        onTriggered: root._applyWindowResize(root._fixedWindowWidth, root._pendingTargetH)
    }

    // The screen-absolute X the island's center is locked to, captured once
    // (from wherever it was already positioned) the first time the window's
    // geometry is ever applied, and reused for every resize after that —
    // including shrinking down for _fullscreenActive and restoring back —
    // so nothing ever needs to (unreliably — see the width/height history
    // above) re-derive it from the window's own possibly-already-moved
    // position.
    property real _islandCenterX: -1

    function _applyWindowResize(targetW, targetH) {
        if (!root.instanceId || !root.screen)
            return
        if (targetW === root._lastSyncedWindowW && targetH === root._lastSyncedWindowH)
            return
        const screenKey = SettingsData.getScreenDisplayName(root.screen)
        if (root._islandCenterX < 0) {
            const initPos = root.instanceData?.positions?.[screenKey]
            const initX = initPos?.x ?? 0
            const initW = initPos?.width ?? targetW
            root._islandCenterX = initX + initW / 2
        }
        const newX = Math.round(root._islandCenterX - targetW / 2)
        root._lastSyncedWindowW = targetW
        root._lastSyncedWindowH = targetH
        SettingsData.updateDesktopWidgetInstancePosition(root.instanceId, screenKey, {
            "width": targetW,
            "height": targetH,
            "x": newX
        })
    }

    function _syncWindowSize() {
        if (!root.instanceId || !root.screen)
            return
        if (root._fullscreenActive) {
            // Shrunk to nearly nothing and, separately, made invisible (see
            // islandRoot's visible binding) — a fullscreen window shouldn't
            // have anything reserving click-blocking space at the top of
            // the screen, let alone something actually drawn there.
            //
            // Also snap the pill's own rendered size to the (by now compact,
            // since _fullscreenActive forces a collapse) target directly,
            // skipping the normal grow/shrink choreography entirely — it's
            // invisible right now regardless, and this guarantees it's
            // already correctly sized by the time it becomes visible again,
            // rather than possibly still showing whatever (even an expanded)
            // size it happened to be at right before fullscreen started.
            root._revealedPillWidth = root._targetPillWidth
            root._revealedPillHeight = root._targetPillHeight
            root._applyWindowResize(2, 2)
            return
        }
        const targetH = Math.max(root.minHeight, Math.round(root.neededWindowHeight) + 20)
        root._pendingTargetH = targetH
        const safeH = Math.max(targetH, root._lastSyncedWindowH)
        root._applyWindowResize(root._fixedWindowWidth, safeH)
        growRevealTimer.restart()
        if (targetH < safeH)
            shrinkSettleTimer.restart()
        else
            shrinkSettleTimer.stop()
    }

    Timer {
        id: windowSizeSyncTimer
        // Long enough to coalesce not just several state properties changing
        // in the same tick (e.g. expanded + historyMode flipping together),
        // but also expandedColumn.implicitHeight itself settling in two
        // separate layout passes rather than one — confirmed via logging:
        // e.g. pill.height computing 232 off an incomplete implicitHeight,
        // then 260 a moment later once layout actually finished. At 20ms
        // that second pass landed as a SEPARATE sync (and thus a second,
        // back-to-back window resize) rather than being coalesced into the
        // first, which read as a stutter/flash of its own on top of
        // everything else.
        interval: 50
        repeat: false
        onTriggered: root._syncWindowSize()
    }

    // neededWindowHeight only signals on change — a component that loads
    // straight into a stable compact state wouldn't otherwise ever get its
    // first sync. instanceId/screen are also populated asynchronously by the
    // wrapper after load (see _syncWindowSize's early-return guard), so
    // re-trigger once they actually show up too, in case they weren't set
    // yet.
    Component.onCompleted: windowSizeSyncTimer.restart()
    onInstanceIdChanged: windowSizeSyncTimer.restart()
    onScreenChanged: windowSizeSyncTimer.restart()

    // True when the current expansion was triggered by hovering the compact
    // pill to preview media (see the HoverHandler on the pill below), rather
    // than by clicking it open. Lets hover-out collapse just that preview
    // without also slamming shut a panel the user deliberately clicked open.
    property bool _hoverExpanded: false

    // force bypasses the critical-toast guard below — only used by the
    // fullscreen handler, which needs the island to actually disappear
    // regardless (a fullscreen app taking over the whole screen overrides
    // "stay visible for an unacknowledged alert").
    function collapseAll(force) {
        // A critical toast (see pushToast) explicitly stays until dismissed
        // via its own ✕ (see dismissToast) — a generic "collapse everything"
        // request (clicking away, clicking the pill again, a hover preview
        // ending, an auto-collapse timer) isn't a deliberate enough action
        // to close the whole panel out from under it. Once the ✕ actually
        // removes it from toastQueue, this stops blocking and collapseAll
        // works normally again.
        if (!force && root.toastQueue.some(t => t.urgency === NotificationUrgency.Critical))
            return
        expanded = false
        toastQueue = toastQueue.filter(t => t.urgency === NotificationUrgency.Critical)
        historyMode = false
        expandedGroupApp = ""
        _hoverExpanded = false
        _toastInSecondary = false
        sourceMenuOpen = false
        currentPage = 0
        _workspaceOsdActive = false
        collapseTimer.stop()
        workspaceOsdTimer.stop()
    }

    // --- Live toast queue ---
    // Verified against qs.Services.NotificationService (DMS quickshell config).
    // NotificationService has no per-notification signal; instead it exposes
    // `property list<NotifWrapper> visibleNotifications`, appended to (new
    // notifications land at the end) with change notification
    // `onVisibleNotificationsChanged`. Each NotifWrapper has `summary` (the
    // freedesktop notification title), `body` (the message), `appName`,
    // `appIcon`, and a `seq` (monotonic id).
    //
    // toastQueue holds the most recent live toasts, newest first, each with
    // its own expiry so a burst of notifications stacks up instead of the
    // latest one silently replacing the others. Capped at maxToastStack so
    // the panel can't grow without bound.
    property var toastQueue: []
    readonly property int maxToastStack: 3
    property int _lastNotifSeq: -1

    // Picks what a notification's avatar should show: the sender's actual
    // media (an attached picture, album art, etc.) if it has one, otherwise
    // falls back to the app icon. rawImage may be a real image URI (file://,
    // http(s)://, or an already-absolute image://icon/ path) or a themed
    // icon reference disguised as one (image://icon/<name>, optionally with
    // a material:/svg:/unicode:/image: sub-prefix) — only the former counts
    // as "real media"; the latter is just another way of specifying an icon
    // and falls through to fallbackIcon instead. Mirrors the same
    // image-vs-icon logic DMS's own native notification popup uses.
    function _notifIconInfo(rawImage, appIcon, appName) {
        rawImage = rawImage || ""
        appIcon = appIcon || ""
        let resolvedImage = rawImage
        let iconFromImage = ""
        if (rawImage.startsWith("image://icon/")) {
            const payload = rawImage.substring(13)
            if (payload.startsWith("/"))
                resolvedImage = "file://" + payload
            else
                iconFromImage = payload
        }
        const hasNotificationImage = resolvedImage !== "" && iconFromImage === ""
        const imageHasSpecialPrefix = iconFromImage.startsWith("material:") || iconFromImage.startsWith("svg:")
                                       || iconFromImage.startsWith("unicode:") || iconFromImage.startsWith("image:")
        let imageSource = ""
        if (hasNotificationImage)
            imageSource = resolvedImage
        else if (!imageHasSpecialPrefix && appIcon
                 && (appIcon.startsWith("file://") || appIcon.startsWith("http://") || appIcon.startsWith("https://") || appIcon.includes("/")))
            imageSource = appIcon
        return {
            imageSource: imageSource,
            fallbackIcon: imageHasSpecialPrefix ? iconFromImage : (appIcon || iconFromImage || ""),
            fallbackText: (appName || "?").charAt(0).toUpperCase()
        }
    }

    function pushToast(wrapper) {
        const iconInfo = root._notifIconInfo(wrapper.image, wrapper.appIcon, wrapper.appName)
        const isCritical = wrapper.urgency === NotificationUrgency.Critical
        const entry = {
            seq: wrapper.seq,
            title: wrapper.summary || wrapper.appName || "Notification",
            body: wrapper.body || "",
            desktopEntry: wrapper.desktopEntry || "",
            imageSource: iconInfo.imageSource,
            fallbackIcon: iconInfo.fallbackIcon,
            fallbackText: iconInfo.fallbackText,
            urgency: wrapper.urgency,
            // Critical (e.g. "battery low") toasts stay until manually
            // dismissed instead of expiring on the usual 5s timer.
            expiresAt: isCritical ? Infinity : Date.now() + 5000
        }
        const combined = [entry, ...root.toastQueue]
        if (combined.length <= root.maxToastStack) {
            root.toastQueue = combined
            return
        }
        // Capping to maxToastStack normally just drops the oldest entry —
        // but that would silently make a still-undismissed critical toast
        // disappear from view under stacking pressure, contradicting "stays
        // until dismissed". Drop the oldest non-critical entry instead if
        // there is one; only fall back to dropping the oldest outright if
        // the whole stack is somehow critical.
        let dropIndex = combined.length - 1
        for (let i = combined.length - 1; i >= 0; i--) {
            if (combined[i].urgency !== NotificationUrgency.Critical) {
                dropIndex = i
                break
            }
        }
        combined.splice(dropIndex, 1)
        root.toastQueue = combined
    }

    // True if a wlr-foreign-toplevel window's appId looks like it belongs to
    // the given desktop entry. appId doesn't always match the desktop file
    // id exactly (case differences, a bare name vs. the full reverse-DNS
    // id), so this checks both the raw notification hint and the resolved
    // entry's canonical id, with and without a trailing ".desktop".
    function _toplevelMatchesEntry(toplevel, entry, rawDesktopEntry) {
        if (!toplevel || !toplevel.appId)
            return false
        const tId = toplevel.appId.toLowerCase()
        const candidates = []
        if (entry && entry.id)
            candidates.push(entry.id.toLowerCase())
        if (rawDesktopEntry)
            candidates.push(rawDesktopEntry.toLowerCase())
        for (const c of candidates) {
            if (tId === c)
                return true
            if (c.endsWith(".desktop") && tId === c.slice(0, -8))
                return true
        }
        return false
    }

    // Focuses the app that sent a notification if it already has a window
    // open, otherwise launches it fresh. Resolved from the freedesktop
    // desktop-entry id stashed on the toast/history entry — no-ops silently
    // if the sender never set one (some apps don't).
    // Also collapses the pill, same as clicking outside it — switching
    // focus away is as much a "done here" signal as an explicit dismiss.
    function openNotificationApp(desktopEntry) {
        if (!desktopEntry)
            return
        const entry = DesktopEntries.heuristicLookup(desktopEntry)
        const toplevels = ToplevelManager.toplevels ? ToplevelManager.toplevels.values : []
        const target = toplevels.find(t => root._toplevelMatchesEntry(t, entry, desktopEntry))
        if (target) {
            target.activate()
            root.collapseAll()
            return
        }
        if (entry) {
            SessionService.launchDesktopEntry(entry)
            root.collapseAll()
        }
    }

    // Toasts are a local display snapshot (see pushToast), not a live view
    // of NotificationService state, so dismissing one here is just a
    // client-side removal — same as how toastPruneTimer already expires
    // them, it doesn't touch the underlying notification/popup.
    function dismissToast(seq) {
        root.toastQueue = root.toastQueue.filter(t => t.seq !== seq)
    }

    // One quick-toggle button on the settings page: an icon in a circle
    // that fills in with the accent color when active, plus a small label
    // underneath. The actual service call happens in the caller's
    // onActivated — this component only renders and detects the click.
    component QuickToggleButton: ColumnLayout {
        id: toggleBtn
        property string iconName: ""
        property bool active: false
        property string label: ""
        signal activated

        Layout.alignment: Qt.AlignHCenter
        spacing: 2

        Rectangle {
            Layout.preferredWidth: 44
            Layout.preferredHeight: 44
            Layout.alignment: Qt.AlignHCenter
            radius: 12
            color: toggleBtn.active ? Theme.withAlpha(root.accentColor, 0.25) : Theme.withAlpha("white", 0.06)
            border.width: toggleBtn.active ? 0 : 1
            border.color: Theme.withAlpha("white", 0.12)

            DankIcon {
                anchors.centerIn: parent
                name: toggleBtn.iconName
                size: 22
                color: toggleBtn.active ? root.accentColor : Theme.outlineVariant
            }

            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    toggleBtn.activated()
                    if (collapseTimer.running)
                        collapseTimer.restart()
                }
            }
        }

        Text {
            Layout.alignment: Qt.AlignHCenter
            text: toggleBtn.label
            color: toggleBtn.active ? root.accentColor : Theme.outlineVariant
            font.pixelSize: Theme.fontSizeSmall - 2
        }
    }

    // Same visual footprint as QuickToggleButton, but for one-shot actions
    // rather than an on/off toggle — no "active" state, just a press. For
    // needsConfirm actions (reboot/poweroff), mirrors the same caution DMS's
    // own PowerMenuModal applies to those two specifically (it uses a
    // hold-to-confirm there; a simpler tap-to-arm-then-tap-again works fine
    // at this size and avoids fighting the page's own swipe gesture with
    // press-and-hold). First tap swaps the icon/color to a "press again to
    // confirm" warning state for armTimeout ms; only the second tap within
    // that window actually fires activated.
    component PowerActionButton: ColumnLayout {
        id: actionBtn
        property string iconName: ""
        property string label: ""
        property bool needsConfirm: false
        property int armTimeout: 3000
        property bool _armed: false
        signal activated

        Layout.alignment: Qt.AlignHCenter
        spacing: 2

        Timer {
            id: disarmTimer
            interval: actionBtn.armTimeout
            onTriggered: actionBtn._armed = false
        }

        Rectangle {
            Layout.preferredWidth: 44
            Layout.preferredHeight: 44
            Layout.alignment: Qt.AlignHCenter
            radius: 12
            color: actionBtn._armed ? Theme.withAlpha(Theme.error, 0.25) : Theme.withAlpha("white", 0.06)
            border.width: actionBtn._armed ? 0 : 1
            border.color: Theme.withAlpha("white", 0.12)

            DankIcon {
                anchors.centerIn: parent
                name: actionBtn._armed ? "warning" : actionBtn.iconName
                size: 22
                color: actionBtn._armed ? Theme.error : Theme.outlineVariant
            }

            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    if (!actionBtn.needsConfirm) {
                        actionBtn.activated()
                        return
                    }
                    if (actionBtn._armed) {
                        disarmTimer.stop()
                        actionBtn._armed = false
                        actionBtn.activated()
                    } else {
                        actionBtn._armed = true
                        disarmTimer.restart()
                    }
                }
            }
        }

        Text {
            Layout.alignment: Qt.AlignHCenter
            text: actionBtn._armed ? "Sure?" : actionBtn.label
            color: actionBtn._armed ? Theme.error : Theme.outlineVariant
            font.pixelSize: Theme.fontSizeSmall - 2
        }
    }

    // Small self-animating 3-bar bounce — not real audio-reactive output
    // (that'd need cava/a shader, way overkill here), just a lightweight
    // "something is playing" indicator. Used both for the compact pill's
    // activity dot and per-entry in the source dropdown (see sourceMenu).
    component EqualizerIndicator: Row {
        id: eqRow
        property bool playing: false
        spacing: 2
        height: 10

        Repeater {
            model: 3

            delegate: Item {
                required property int index
                width: 2
                height: 10

                Rectangle {
                    id: bar
                    width: parent.width
                    radius: 1
                    color: root.accentColor
                    anchors.bottom: parent.bottom
                    height: 3

                    SequentialAnimation {
                        running: eqRow.playing
                        loops: Animation.Infinite
                        NumberAnimation { target: bar; property: "height"; to: 9; duration: 260 + index * 40; easing.type: Easing.InOutSine }
                        NumberAnimation { target: bar; property: "height"; to: 4; duration: 220 + index * 30; easing.type: Easing.InOutSine }
                        NumberAnimation { target: bar; property: "height"; to: 10 - index; duration: 300 - index * 20; easing.type: Easing.InOutSine }
                        NumberAnimation { target: bar; property: "height"; to: 3; duration: 240 + index * 10; easing.type: Easing.InOutSine }
                    }
                }
            }
        }
    }

    // Shared between the main pill's own toast stack and the secondary
    // popup (see secondaryToast) — same row, same click-to-open/dismiss
    // behavior, just two different places it can be instantiated.
    // Wrapped in a Rectangle (rather than being the RowLayout directly)
    // specifically so critical notifications (see pushToast/NotificationUrgency)
    // can get a red accent background/border — everything inside is
    // otherwise unchanged, just inset by a small fixed margin so normal
    // toasts don't shift size depending on whether the border is drawn.
    component ToastRow: Rectangle {
        id: toastRowRoot
        required property var modelData
        required property int index

        readonly property bool isCritical: modelData.urgency === NotificationUrgency.Critical

        Layout.fillWidth: true
        implicitHeight: toastRowLayout.implicitHeight + Theme.spacingXS * 2
        radius: 8
        color: isCritical ? Theme.withAlpha(Theme.error, 0.14) : "transparent"
        border.width: isCritical ? 1 : 0
        border.color: Theme.error

        RowLayout {
            id: toastRowLayout
            anchors.fill: parent
            anchors.margins: Theme.spacingXS
            spacing: Theme.spacingXS

            // The notification's own media (attached picture, album art, etc.)
            // if it has one, otherwise the sending app's icon — see _notifIconInfo.
            DankCircularImage {
                Layout.preferredWidth: 28
                Layout.preferredHeight: 28
                Layout.alignment: Qt.AlignTop
                imageSource: toastRowRoot.modelData.imageSource
                fallbackIcon: toastRowRoot.modelData.fallbackIcon
                fallbackText: toastRowRoot.modelData.fallbackText
            }

            // Plain Item (not a Layout) so the MouseArea can anchor-fill it
            // without fighting the layout's own sizing — same pattern as the
            // history header row below. Both Texts stay single-line (no
            // wordWrap) specifically so the Item's implicitHeight, sourced from
            // toastTextColumn's implicitHeight, never depends on a width that
            // isn't known until this same layout pass finishes — that circular
            // dependency previously collapsed the click target to zero size,
            // silently dropping every click through to the pill's background
            // MouseArea.
            Item {
                Layout.fillWidth: true
                implicitHeight: toastTextColumn.implicitHeight

                ColumnLayout {
                    id: toastTextColumn
                    anchors.left: parent.left
                    anchors.right: parent.right
                    spacing: 2

                    Text {
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: toastRowRoot.modelData.title
                        color: toastRowRoot.isCritical ? Theme.error : root.accentColor
                        opacity: toastRowRoot.index === 0 ? 1 : 0.75
                        font.pixelSize: Theme.fontSizeSmall
                        font.weight: Font.Bold
                    }
                    Text {
                        Layout.fillWidth: true
                        visible: text.length > 0
                        elide: Text.ElideRight
                        maximumLineCount: 1
                        text: toastRowRoot.modelData.body
                        color: "white"
                        opacity: toastRowRoot.index === 0 ? 1 : 0.75
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        // openNotificationApp must run FIRST and to completion.
                        // Reassigning root.toastQueue (what dismissToast does)
                        // makes the Repeater tear down this very delegate
                        // synchronously — and once that happens mid-handler, the
                        // QML engine abandons the rest of this signal handler's
                        // bytecode outright, not just stale property reads. So
                        // dismiss is deferred via Qt.callLater, decoupling it
                        // from this call stack entirely; it's a harmless no-op
                        // if openNotificationApp's own collapseAll() already
                        // cleared the queue.
                        const seq = toastRowRoot.modelData.seq
                        const desktopEntry = toastRowRoot.modelData.desktopEntry
                        root.openNotificationApp(desktopEntry)
                        Qt.callLater(() => root.dismissToast(seq))
                    }
                }
            }

            Text {
                Layout.alignment: Qt.AlignTop
                text: "✕"
                color: Theme.outlineVariant
                opacity: closeToastArea.containsMouse ? 1 : 0.6
                font.pixelSize: Theme.fontSizeSmall

                MouseArea {
                    id: closeToastArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.dismissToast(toastRowRoot.modelData.seq)
                }
            }
        }
    }

    // True when the panel was opened by a manual click rather than a fresh
    // notification arriving; shows recent history instead of the live toast.
    property bool historyMode: false
    readonly property int historyMaxItems: 10

    // Which app's stack is expanded in the history list, "" if none. Only
    // one at a time so the panel's fixed height stays predictable.
    property string expandedGroupApp: ""

    // Groups NotificationService.historyList (newest-first, plain objects —
    // not NotifWrapper) by appName, keeping each group at the position of
    // its most recent notification. Recomputes whenever the history changes.
    readonly property var groupedHistory: {
        const list = NotificationService.historyList || []
        const groups = []
        const indexByApp = {}
        for (const item of list) {
            const key = item.appName || "?"
            if (key in indexByApp) {
                groups[indexByApp[key]].items.push(item)
            } else {
                indexByApp[key] = groups.length
                groups.push({ appName: key, items: [item] })
            }
        }
        return groups.slice(0, historyMaxItems)
    }

    // Prunes expired toasts out of toastQueue individually, rather than a
    // single timer clearing the whole thing — so an older toast in a stack
    // can disappear while a newer one (clicked open just after) stays put.
    Timer {
        id: toastPruneTimer
        interval: 250
        repeat: true
        running: root.toastQueue.length > 0
        onTriggered: {
            const now = Date.now()
            const remaining = root.toastQueue.filter(t => t.expiresAt > now)
            if (remaining.length !== root.toastQueue.length)
                root.toastQueue = remaining
        }
    }

    Connections {
        target: NotificationService

        function onVisibleNotificationsChanged() {
            if (!root.notificationsEnabled)
                return
            const list = NotificationService.visibleNotifications
            if (!list || list.length === 0)
                return
            // Pick up every notification since we last looked, not just the
            // newest — a burst arriving faster than this handler processes
            // them would otherwise silently drop all but the last one.
            const newOnes = list.filter(n => n && n.seq > root._lastNotifSeq)
            if (newOnes.length === 0)
                return
            newOnes.sort((a, b) => a.seq - b.seq)
            root._lastNotifSeq = newOnes[newOnes.length - 1].seq

            // Actually viewing the notifications page in history mode: the
            // new notification just lands in that live list on its own
            // (groupedHistory recomputes from NotificationService.historyList
            // automatically) — no need for a redundant secondary popup on
            // top of a view that already shows it.
            const viewingHistory = root.expanded && root.historyMode && root.currentPage === 1
            const hasCritical = newOnes.some(n => n.urgency === NotificationUrgency.Critical)
            for (const n of newOnes)
                root.pushToast(n)
            // A real notification means this is no longer "just" a hover
            // preview — moving the mouse away shouldn't collapse it as an
            // accidental side effect of that; it now needs its own explicit
            // dismissal.
            root._hoverExpanded = false
            if (viewingHistory) {
                root._toastInSecondary = false
            } else if (root.expanded) {
                // Already open on some other page (media, settings, or
                // history but scrolled/swiped away, or was just a hover
                // preview) — don't yank the user to a different page just
                // because a notification arrived; surface it non-disruptively
                // in the small popup below the pill instead (see
                // secondaryToast).
                root._toastInSecondary = true
            } else {
                // Fully collapsed — auto-pop open straight to the
                // notifications page to show it.
                root.historyMode = false
                root.currentPage = 1
                root.expanded = true
                root._toastInSecondary = false
                // A critical toast (see pushToast) stays until dismissed —
                // don't undercut that by auto-collapsing the whole panel
                // out from under it a few seconds later.
                if (hasCritical)
                    collapseTimer.stop()
                else
                    collapseTimer.restart()
            }
        }
    }

    SystemClock {
        id: clock
        precision: root.showSeconds ? SystemClock.Seconds : SystemClock.Minutes
    }

    // Only used for the auto-popup toast on a fresh notification — manual
    // opens (click) stay open until closed explicitly, see collapseAll().
    Timer {
        id: collapseTimer
        interval: root.autoCollapseMs
        onTriggered: root.collapseAll()
    }

    // A small safety margin between _wantsKeyboardFocus becoming true (which
    // is what makes acceptsExclusiveKeyboardFocus/WlrKeyboardFocus.Exclusive
    // become true, see above) and actually calling forceActiveFocus() —
    // belt-and-braces left over from when this used OnDemand instead, which
    // really did need it (OnDemand only makes a surface *eligible*, and
    // calling forceActiveFocus in the exact same tick as requesting it raced
    // the compositor actually applying that Wayland-level mode change,
    // silently losing the focus grab). Exclusive is a stronger,
    // unconditional request the compositor must honor immediately, so this
    // delay shouldn't actually be load-bearing any more — kept anyway since
    // it's harmless.
    Timer {
        id: focusGrabTimer
        interval: 30
        repeat: false
        onTriggered: root.forceActiveFocus()
    }

    Item {
        id: islandRoot
        anchors.top: parent.top
        anchors.horizontalCenter: parent.horizontalCenter
        width: pill.width
        height: pill.height
        // _fullscreenHidden, not _fullscreenActive directly — the window
        // shrinks to near-nothing too (_syncWindowSize), but that alone
        // would still leave a tiny fully-transparent-but-technically-there
        // sliver; this is the actual "draw nothing at all" switch. Using
        // _fullscreenHidden specifically (rather than !_fullscreenActive)
        // is what keeps this hidden a little past the moment fullscreen
        // actually ends, until the window's restore-resize should have
        // landed — see _fullscreenHidden's own comment for why that matters.
        visible: !root._fullscreenHidden

        Rectangle {
            id: pill
            // Compact state is a bottom-rounded tab (fully rounded ends). The
            // expanded state is a content card, not a stadium shape —
            // height/2 would give it a 60px radius that crowds the header
            // text into the curve, so it gets a fixed, more modest corner
            // radius instead. Top corners always stay square: the widget
            // sits flush against the top of the screen, so a rounded top
            // edge would look like it's floating disconnected from it.
            readonly property real cornerRadius: root.expanded ? Theme.cornerRadius + 8 : height / 2
            topLeftRadius: 0
            topRightRadius: 0
            bottomLeftRadius: cornerRadius
            bottomRightRadius: cornerRadius
            color: Theme.withAlpha(Theme.surfaceContainer, root.bgOpacity)
            clip: true

            // Media gets extra width — it's meant to be the prominent,
            // glanceable view (hovering reveals it), with room for album art
            // and a full transport control row that toast/history don't need.
            //
            // Bound to root._revealedPillWidth/Height — NOT directly to
            // root.expanded/showingMedia/etc — so growing only starts a
            // short beat after the real window has already grown to fit it
            // (see growRevealTimer). The window itself is sized off
            // _targetPillWidth/Height instead (see _syncWindowSize), which
            // updates immediately rather than waiting for this Behavior.
            width: root._revealedPillWidth
            height: root._revealedPillHeight

            // Disabled outright (not just skipped) while _fullscreenActive:
            // a Behavior intercepts a property change regardless of whether
            // that change was itself meant to be an instant snap (see
            // _syncWindowSize's fullscreen branch, which sets
            // _revealedPillWidth/Height directly) — leaving this enabled
            // meant the pill still visibly animated from its old size down
            // to compact before disappearing, i.e. exactly the "collapses"
            // look that shouldn't happen for a fullscreen-triggered hide.
            Behavior on width {
                enabled: !root._fullscreenActive
                NumberAnimation { duration: 260; easing.type: Easing.OutExpo }
            }
            Behavior on height {
                enabled: !root._fullscreenActive
                NumberAnimation { duration: 260; easing.type: Easing.OutExpo }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    if (root.expanded) {
                        if (root._hoverExpanded) {
                            // Currently just a hover media preview — treat the
                            // click as "pin it open" rather than "close": stay
                            // on whatever page is currently showing (media,
                            // unless already swiped away), just stop treating
                            // mouse-out as a reason to auto-collapse it.
                            // Keyboard focus is granted reactively while the
                            // mouse is over the pill regardless (see
                            // _wantsKeyboardFocus above), nothing to do here.
                            root._hoverExpanded = false
                            root.historyMode = true
                        } else {
                            root.collapseAll()
                        }
                    } else {
                        root.historyMode = true
                        root.currentPage = 1
                        root.expanded = true
                        // No collapseTimer here on purpose: a manually opened
                        // panel stays open until clicked again or dismissed
                        // via the outside-click backdrop below.
                    }
                }
            }

            // Hovering the compact pill previews currently-playing media
            // without needing a click — only when there's actually something
            // to show (a player exists) and nothing else already has the
            // panel open (a toast, or a manually-opened history view). Delayed
            // so a mouse just passing over the pill on its way to a click
            // doesn't flash the preview open first.
            Timer {
                id: hoverExpandTimer
                interval: 350
                repeat: false
                onTriggered: {
                    // Only stopped on hover-exit, not on other interactions —
                    // if a click (or a notification arriving) already opened
                    // something in the time since this timer started, firing
                    // anyway would forcibly stomp back over it with the media
                    // preview. Re-check we're still in the exact state that
                    // started it, not just trust that we still are.
                    if (root.expanded || root.player === null)
                        return
                    root.historyMode = false
                    root.currentPage = 0
                    root.expanded = true
                    root._hoverExpanded = true
                }
            }

            // Debounces the collapse triggered by hover-exit below. Expanding
            // resizes and recenters the actual reserved window (see
            // _syncWindowSize) — that geometry change can itself shift the
            // window out from under a stationary cursor, which the compositor
            // reports as a genuine pointer-leave even though the user never
            // moved. Reacting to that immediately closed the preview the
            // instant it opened; waiting briefly lets a real hover-exit still
            // close it promptly while absorbing the resize-induced blip.
            Timer {
                id: hoverCollapseTimer
                interval: 200
                repeat: false
                onTriggered: {
                    if (root._hoverExpanded)
                        root.collapseAll()
                }
            }

            // Tracks pill's own bounds automatically (its implicit target),
            // which keeps working as the pill grows on expansion since that
            // growth is anchored at the same top edge the pointer is already
            // over.
            HoverHandler {
                id: pillHover
                onHoveredChanged: {
                    if (hovered) {
                        hoverCollapseTimer.stop()
                        if (!root.expanded && root.player !== null)
                            hoverExpandTimer.restart()
                    } else {
                        hoverExpandTimer.stop()
                        hoverCollapseTimer.restart()
                    }
                }
            }

            // --- Compact content: dot (media activity) + time ---
            // Top-anchored with a margin replicating "centered in a 36px
            // pill" specifically, rather than anchors.centerIn: parent —
            // the workspace OSD (see workspaceNameText below) grows this
            // pill a bit taller than 36 without ever going through the real
            // expanded state, and centerIn would have re-centered this row
            // into that extra height instead of leaving it exactly where it
            // sits normally, with the new text simply appearing below it.
            RowLayout {
                id: compactRow
                anchors.top: parent.top
                anchors.topMargin: Math.max(0, (36 - implicitHeight) / 2)
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: Theme.spacingS
                visible: !root.expanded
                opacity: root.expanded ? 0 : 1
                Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 150 } }

                // Notification activity dot — only for the toast case now;
                // media gets its own mini equalizer below instead.
                Rectangle {
                    visible: root.toastQueue.length > 0
                    width: 8
                    height: 8
                    radius: 4
                    color: root.accentColor

                    // Little pulse when a fresh notification lands
                    SequentialAnimation on scale {
                        running: root.toastQueue.length > 0
                        loops: 2
                        NumberAnimation { to: 1.4; duration: 180; easing.type: Easing.OutQuad }
                        NumberAnimation { to: 1.0; duration: 180; easing.type: Easing.InQuad }
                    }
                }

                // Mini equalizer — replaces the plain dot while media is
                // playing (and no toast is currently taking priority).
                EqualizerIndicator {
                    playing: root.toastQueue.length === 0
                             && root.player !== null
                             && root.player.playbackState === MprisPlaybackState.Playing
                    visible: playing
                }

                Text {
                    text: clock.date
                          ? clock.date.toLocaleTimeString(Qt.locale(), root.showSeconds ? "hh:mm:ss" : "hh:mm")
                          : ""
                    color: "white"
                    font.pixelSize: Theme.fontSizeSmall
                    font.weight: Font.Medium
                }

                // Battery — only shown once it's actually low (see
                // SettingsData.batteryLowThreshold, DMS's own configurable
                // threshold for this), so the compact pill isn't permanently
                // a few pixels wider than it needs to be on a laptop that's
                // just sitting comfortably charged.
                DankIcon {
                    visible: BatteryService.isLowBattery
                    name: BatteryService.getBatteryIcon()
                    size: 14
                    color: BatteryService.isCharging ? "white" : Theme.error
                }
                Text {
                    visible: BatteryService.isLowBattery
                    text: BatteryService.batteryLevel + "%"
                    color: BatteryService.isCharging ? "white" : Theme.error
                    font.pixelSize: Theme.fontSizeSmall
                    font.weight: Font.Medium
                }
            }

            // Workspace-switch OSD — see _showWorkspaceOsd. Appears directly
            // below the compact row above without moving it, growing the
            // pill a bit taller to reveal it (see _targetPillHeight); named
            // if the workspace has one, otherwise just its number.
            Text {
                anchors.top: compactRow.bottom
                anchors.topMargin: 2
                anchors.horizontalCenter: parent.horizontalCenter
                visible: !root.expanded && root._workspaceOsdActive
                opacity: (!root.expanded && root._workspaceOsdActive) ? 1 : 0
                Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 150 } }
                text: {
                    const w = root._screenWorkspaces.find(w => w.is_active)
                    return (w && w.name) ? w.name : "Workspace " + (root._activeWorkspaceIdx + 1)
                }
                color: Theme.outlineVariant
                font.pixelSize: Theme.fontSizeSmall
            }

            // --- Expanded content: time, date, media ---
            // Anchored top/left/right only (no bottom) so its implicit height
            // — which pill.height above derives from — doesn't feed back into
            // its own position. This keeps the clock/date row pinned at a
            // fixed vertical spot regardless of how tall the content below it
            // ends up being, instead of drifting with each notification.
            ColumnLayout {
                id: expandedColumn
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: Theme.spacingM
                spacing: Theme.spacingXS
                visible: root.expanded
                opacity: root.expanded ? 1 : 0
                Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 220 } }

                // Plain Item (not a Layout) so the swipe MouseArea can
                // anchor-fill it without fighting the layout's own sizing —
                // same pattern used throughout this file (toast rows,
                // history header row, etc). A DragHandler here originally,
                // but it lost the gesture to the outer pill's own
                // click-to-collapse MouseArea — a nested MouseArea is what
                // actually takes priority over a sibling-of-ancestor
                // MouseArea in this codebase, not a PointerHandler.
                Item {
                    Layout.fillWidth: true
                    implicitHeight: headerRow.implicitHeight

                    RowLayout {
                        id: headerRow
                        anchors.left: parent.left
                        anchors.right: parent.right

                        Text {
                            text: clock.date
                                  ? clock.date.toLocaleTimeString(Qt.locale(), root.showSeconds ? "hh:mm:ss" : "hh:mm")
                                  : ""
                            color: "white"
                            font.pixelSize: Theme.fontSizeLarge
                            font.weight: Font.Bold
                        }

                        Item { Layout.fillWidth: true }

                        Text {
                            text: clock.date ? clock.date.toLocaleDateString(Qt.locale(), "ddd d MMM") : ""
                            color: Theme.outlineVariant
                            font.pixelSize: Theme.fontSizeSmall
                        }
                    }

                    // Swipe left/right anywhere on the header to flip
                    // between the media, notifications, and settings pages.
                    // Scoped to the header specifically (rather than the
                    // whole pill) since it's the one area with no
                    // buttons/list rows of its own to steal the gesture from.
                    MouseArea {
                        id: headerSwipeArea
                        anchors.fill: parent
                        property real pressX: 0

                        onPressed: mouse => {
                            pressX = mouse.x
                        }
                        onReleased: mouse => {
                            const dx = mouse.x - pressX
                            if (dx < -40 && root.currentPage < 2) {
                                root.currentPage += 1
                            } else if (dx > 40 && root.currentPage > 0) {
                                root.currentPage -= 1
                            } else {
                                // Not a real swipe — this MouseArea sits on top of
                                // (and otherwise would swallow clicks meant for) the
                                // outer pill MouseArea, so replicate its behavior
                                // for a plain tap: same as clicking anywhere else on
                                // an already-expanded pill.
                                if (root._hoverExpanded) {
                                    root._hoverExpanded = false
                                    root.historyMode = true
                                } else {
                                    root.collapseAll()
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    height: 1
                    color: Theme.withAlpha("white", 0.08)
                }

                // Page dots — a swipe gesture alone isn't very discoverable,
                // this at least hints there's more than one page to find.
                Row {
                    Layout.alignment: Qt.AlignHCenter
                    spacing: 5

                    Repeater {
                        model: 3

                        delegate: Rectangle {
                            required property int index
                            width: 5
                            height: 5
                            radius: 2.5
                            color: root.currentPage === index ? root.accentColor : Theme.outlineVariant
                            opacity: root.currentPage === index ? 1 : 0.5
                        }
                    }
                }


                // Power actions — top of the notifications page specifically
                // (not settings), so they're reachable without needing to
                // swipe all the way past it first. Gated to historyMode too,
                // not just currentPage === 1 — a fresh notification
                // auto-popping the panel open (historyMode false, see
                // onVisibleNotificationsChanged) shows just the toast; power
                // buttons have no business appearing right above an urgent
                // alert someone hasn't even acted on yet. Only actually
                // opening/viewing history (a deliberate action) shows this.
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacingS
                    visible: root.currentPage === 1 && root.historyMode
                    opacity: (root.currentPage === 1 && root.historyMode) ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    spacing: Theme.spacingS

                    RowLayout {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignHCenter
                        spacing: Theme.spacingM

                        PowerActionButton {
                            iconName: "lock"
                            label: "Lock"
                            onActivated: {
                                root.collapseAll()
                                IdleService.lockRequested()
                            }
                        }
                        PowerActionButton {
                            iconName: "bedtime"
                            label: "Suspend"
                            onActivated: {
                                root.collapseAll()
                                SessionService.suspend()
                            }
                        }
                        PowerActionButton {
                            iconName: "restart_alt"
                            label: "Reboot"
                            needsConfirm: true
                            onActivated: {
                                root.collapseAll()
                                SessionService.reboot()
                            }
                        }
                        PowerActionButton {
                            iconName: "power_settings_new"
                            label: "Power Off"
                            needsConfirm: true
                            onActivated: {
                                root.collapseAll()
                                SessionService.poweroff()
                            }
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        height: 1
                        color: Theme.withAlpha("white", 0.08)
                    }
                }

                // Live toast stack — each fresh notification gets its own row
                // (newest on top, slightly more prominent) instead of the
                // latest one replacing whatever was already showing. Lives on
                // the notifications page (1); hidden once history is opened
                // manually, though queued toasts keep expiring in the
                // background regardless.
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacingS
                    visible: root.mainPillShowsToast && root.currentPage === 1
                    // visible flips true the instant this becomes the active
                    // page/content — layout inclusion (and so the pill's own
                    // resize) happens immediately either way, but opacity
                    // fading in from 0 separately means the content itself
                    // eases in rather than popping in at full strength before
                    // the pill has finished resizing around it. Children
                    // don't need their own copy of this — opacity composites
                    // down through the tree in QML.
                    opacity: root.mainPillShowsToast && root.currentPage === 1 ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    spacing: Theme.spacingXS

                    // Clicking the text opens the sending app; the ✕ is the
                    // only way to clear a toast now that the row itself no
                    // longer dismisses the panel (that's the outer pill's
                    // job, see the MouseArea above).
                    Repeater {
                        model: root.toastQueue
                        delegate: ToastRow {}
                    }
                }

                // Recent notification history — shown when the panel was
                // opened by a manual click (see historyMode above), not for
                // the live single-notification toast. Notifications from the
                // same app stack into one row (see groupedHistory above);
                // clicking a stack header toggles it open in place, clicking
                // a single (unstacked) notification or an item inside an
                // expanded stack opens the app that sent it. Each row's ✕
                // dismisses it from history instead.
                ColumnLayout {
                    id: historyColumn
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacingS
                    // Fixed rather than fillHeight: pill.height is derived
                    // from expandedColumn's implicit height (see above), so
                    // this needs a well-defined size of its own to feed into
                    // that rather than "whatever's left" — a fillHeight item
                    // has no implicit size, which would break the calculation.
                    // Only reserve the full scrollable-list allotment when
                    // there's actually something to scroll through; otherwise
                    // just enough for the "No notifications yet" line, so
                    // clearing everything shrinks the card instead of leaving
                    // a big empty gap above that text.
                    Layout.preferredHeight: NotificationService.historyList.length > 0 ? 160 : 28
                    visible: root.historyMode && root.currentPage === 1
                    opacity: root.historyMode && root.currentPage === 1 ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    spacing: Theme.spacingS
                    clip: true

                    RowLayout {
                        Layout.fillWidth: true
                        visible: NotificationService.historyList.length > 0

                        Item { Layout.fillWidth: true }

                        Text {
                            text: "Clear all"
                            color: Theme.outlineVariant
                            font.pixelSize: Theme.fontSizeSmall
                            font.underline: clearAllArea.containsMouse

                            MouseArea {
                                id: clearAllArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    NotificationService.clearHistory()
                                    root.expandedGroupApp = ""
                                }
                            }
                        }
                    }

                    // Right margin reserves room for the vertical scrollbar
                    // (DankScrollbar, ~10px wide, docked as an overlay on
                    // the flickable's right edge) so it doesn't sit on top
                    // of each row's ✕.
                    DankFlickable {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        clip: true
                        contentWidth: width
                        contentHeight: historyItemsColumn.implicitHeight

                        ColumnLayout {
                            id: historyItemsColumn
                            width: parent.width - 14
                            spacing: Theme.spacingS

                            Repeater {
                                model: root.historyMode ? root.groupedHistory : []

                                delegate: ColumnLayout {
                                    id: groupDelegate
                                    required property var modelData
                                    required property int index

                                    readonly property bool isStack: modelData.items.length > 1
                                    readonly property bool isExpanded: isStack && root.expandedGroupApp === modelData.appName

                                    Layout.fillWidth: true
                                    spacing: 2

                                    // Stack/single header row — always the most recent item for
                                    // this app. Clicking it opens the sending app for a single
                                    // notification, or toggles the stack open/closed for a
                                    // grouped one; the ✕ is the only way to clear it from
                                    // history now.
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: Theme.spacingXS

                                        DankCircularImage {
                                            readonly property var iconInfo: root._notifIconInfo(modelData.items[0].image, modelData.items[0].appIcon, modelData.appName)

                                            Layout.preferredWidth: 28
                                            Layout.preferredHeight: 28
                                            Layout.alignment: Qt.AlignTop
                                            imageSource: iconInfo.imageSource
                                            fallbackIcon: iconInfo.fallbackIcon
                                            fallbackText: iconInfo.fallbackText
                                        }

                                        // Plain Item (not a Layout) so the MouseArea can
                                        // anchor-fill it without fighting the layout's own sizing.
                                        Item {
                                            Layout.fillWidth: true
                                            implicitHeight: headerColumn.implicitHeight

                                            ColumnLayout {
                                                id: headerColumn
                                                anchors.left: parent.left
                                                anchors.right: parent.right
                                                spacing: 0

                                                RowLayout {
                                                    Layout.fillWidth: true
                                                    spacing: Theme.spacingXS

                                                    Text {
                                                        Layout.fillWidth: true
                                                        elide: Text.ElideRight
                                                        text: (modelData.appName || "Notification")
                                                              + (groupDelegate.isStack ? " (" + modelData.items.length + ")" : "")
                                                              + (modelData.items[0].summary ? " — " + modelData.items[0].summary : "")
                                                        color: groupDelegate.index === 0 ? root.accentColor : "white"
                                                        opacity: groupDelegate.index === 0 ? 1 : 0.7
                                                        font.pixelSize: Theme.fontSizeSmall
                                                        font.weight: groupDelegate.index === 0 ? Font.Bold : Font.Normal
                                                    }
                                                }

                                                Text {
                                                    Layout.fillWidth: true
                                                    visible: text.length > 0
                                                    elide: Text.ElideRight
                                                    maximumLineCount: 1
                                                    text: modelData.items[0].body || ""
                                                    color: Theme.outlineVariant
                                                    opacity: groupDelegate.index === 0 ? 1 : 0.7
                                                    font.pixelSize: Theme.fontSizeSmall
                                                }
                                            }

                                            MouseArea {
                                                anchors.fill: parent
                                                cursorShape: Qt.PointingHandCursor
                                                onClicked: {
                                                    if (groupDelegate.isStack) {
                                                        root.expandedGroupApp = groupDelegate.isExpanded ? "" : modelData.appName
                                                    } else {
                                                        // openNotificationApp first, uninterrupted;
                                                        // removeFromHistory changes historyList (and
                                                        // this Repeater's model via groupedHistory),
                                                        // tearing down this delegate and aborting the
                                                        // rest of the handler if run first. See the
                                                        // toast handler above for the full story.
                                                        const id = modelData.items[0].id
                                                        const desktopEntry = modelData.items[0].desktopEntry
                                                        root.openNotificationApp(desktopEntry)
                                                        Qt.callLater(() => NotificationService.removeFromHistory(id))
                                                    }
                                                }
                                            }
                                        }

                                        Text {
                                            Layout.alignment: Qt.AlignTop
                                            text: "✕"
                                            color: Theme.outlineVariant
                                            opacity: headerCloseArea.containsMouse ? 1 : 0.6
                                            font.pixelSize: Theme.fontSizeSmall

                                            MouseArea {
                                                id: headerCloseArea
                                                anchors.fill: parent
                                                hoverEnabled: true
                                                cursorShape: Qt.PointingHandCursor
                                                onClicked: {
                                                    // Clearing a stack's header drops every item in
                                                    // it, not just the newest one shown here.
                                                    for (const it of modelData.items)
                                                        NotificationService.removeFromHistory(it.id)
                                                    if (groupDelegate.isExpanded)
                                                        root.expandedGroupApp = ""
                                                }
                                            }
                                        }
                                    }

                                    // Individual items inside an expanded stack (skips the
                                    // first — it's already shown in the header above)
                                    Repeater {
                                        model: groupDelegate.isExpanded ? groupDelegate.modelData.items.slice(1) : []

                                        delegate: RowLayout {
                                            required property var modelData

                                            Layout.fillWidth: true
                                            Layout.leftMargin: Theme.spacingM
                                            spacing: Theme.spacingXS

                                            Text {
                                                Layout.fillWidth: true
                                                elide: Text.ElideRight
                                                maximumLineCount: 1
                                                text: (modelData.summary || "") + (modelData.body ? " — " + modelData.body : "")
                                                color: "white"
                                                opacity: 0.7
                                                font.pixelSize: Theme.fontSizeSmall

                                                MouseArea {
                                                    anchors.fill: parent
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: {
                                                        const id = modelData.id
                                                        const desktopEntry = modelData.desktopEntry
                                                        root.openNotificationApp(desktopEntry)
                                                        Qt.callLater(() => NotificationService.removeFromHistory(id))
                                                    }
                                                }
                                            }

                                            Text {
                                                text: "✕"
                                                color: Theme.outlineVariant
                                                opacity: itemCloseArea.containsMouse ? 1 : 0.6
                                                font.pixelSize: Theme.fontSizeSmall

                                                MouseArea {
                                                    id: itemCloseArea
                                                    anchors.fill: parent
                                                    hoverEnabled: true
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: NotificationService.removeFromHistory(modelData.id)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Text {
                        visible: root.historyMode && NotificationService.historyList.length === 0
                        text: "No notifications yet"
                        color: Theme.outlineVariant
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacingS
                    visible: root.showingMedia
                    opacity: root.showingMedia ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    spacing: Theme.spacingS

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.spacingM

                        DankCircularImage {
                            Layout.preferredWidth: 64
                            Layout.preferredHeight: 64
                            imageSource: root.player ? (root.player.trackArtUrl || "") : ""
                            fallbackIcon: "music_note"
                            fallbackText: ""
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 2

                            Text {
                                Layout.fillWidth: true
                                elide: Text.ElideRight
                                text: root.player ? (root.player.trackTitle || "Unknown title") : ""
                                color: "white"
                                font.pixelSize: Theme.fontSizeMedium
                                font.weight: Font.Bold
                            }
                            Text {
                                Layout.fillWidth: true
                                visible: text.length > 0
                                elide: Text.ElideRight
                                text: root.player ? (root.player.trackArtist || "") : ""
                                color: Theme.outlineVariant
                                font.pixelSize: Theme.fontSizeSmall
                            }
                        }

                        // Current source, as a pill you can click to pick a
                        // different one — only worth showing when there
                        // actually is another player running to switch to.
                        // The dropdown itself (sourceMenu) lives outside the
                        // pill's clipped bounds, see below.
                        Rectangle {
                            id: sourceButton

                            Layout.alignment: Qt.AlignTop
                            Layout.preferredWidth: sourceButtonRow.implicitWidth + Theme.spacingS * 2
                            Layout.preferredHeight: 28
                            visible: root.hasSwitchableSources
                            radius: height / 2
                            color: Theme.withAlpha(root.accentColor, (sourceButtonArea.containsMouse || root.sourceMenuOpen) ? 0.25 : 0.15)

                            RowLayout {
                                id: sourceButtonRow
                                anchors.centerIn: parent
                                spacing: 4

                                DankCircularImage {
                                    Layout.preferredWidth: 18
                                    Layout.preferredHeight: 18
                                    imageSource: ""
                                    fallbackIcon: root.player ? (root.player.desktopEntry || "") : ""
                                    fallbackText: root.player ? (root.player.identity || "?").charAt(0).toUpperCase() : ""
                                }
                                Text {
                                    text: "▾"
                                    color: root.accentColor
                                    font.pixelSize: Theme.fontSizeSmall
                                }
                            }

                            MouseArea {
                                id: sourceButtonArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    // QML anchors only resolve correctly between a
                                    // parent, a sibling, or a child of a sibling —
                                    // sourceButton (several Layouts deep inside pill)
                                    // and sourceMenu (a sibling of pill) don't
                                    // qualify, so anchoring sourceMenu straight to
                                    // sourceButton silently computed the wrong
                                    // position. mapToItem gives the real one instead,
                                    // computed fresh each time the menu opens (its
                                    // position doesn't change while open, so this
                                    // doesn't need to be a live binding).
                                    if (!root.sourceMenuOpen) {
                                        const pos = sourceButton.mapToItem(islandRoot, 0, sourceButton.height)
                                        sourceMenu.x = Math.max(0, Math.min(islandRoot.width - sourceMenu.width, pos.x + sourceButton.width - sourceMenu.width))
                                        sourceMenu.y = pos.y + Theme.spacingXS
                                    }
                                    root.sourceMenuOpen = !root.sourceMenuOpen
                                }
                            }
                        }
                    }

                    // Transport controls. Each button is a fixed-size circle
                    // regardless of its glyph or enabled state, so toggling
                    // play/pause (or anything else) never nudges the layout —
                    // that's what caused the shift the old text-only button had.
                    RowLayout {
                        Layout.fillWidth: true
                        Layout.topMargin: Theme.spacingXS
                        spacing: Theme.spacingL

                        Item { Layout.fillWidth: true }

                        Rectangle {
                            readonly property bool canUse: root.player && root.player.canGoPrevious

                            Layout.preferredWidth: 36
                            Layout.preferredHeight: 36
                            radius: width / 2
                            color: prevArea.containsMouse && canUse ? Theme.withAlpha(root.accentColor, 0.15) : "transparent"
                            opacity: canUse ? 1 : 0.35

                            DankIcon {
                                anchors.centerIn: parent
                                name: "skip_previous"
                                size: 20
                                color: root.accentColor
                            }

                            MouseArea {
                                id: prevArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                enabled: parent.canUse
                                onClicked: {
                                    root.player.previous()
                                    if (collapseTimer.running)
                                        collapseTimer.restart()
                                }
                            }
                        }

                        Rectangle {
                            readonly property bool canUse: root.player && root.player.canTogglePlaying

                            Layout.preferredWidth: 44
                            Layout.preferredHeight: 44
                            radius: width / 2
                            color: Theme.withAlpha(root.accentColor, playPauseArea.containsMouse && canUse ? 0.25 : 0.15)
                            opacity: canUse ? 1 : 0.35

                            DankIcon {
                                anchors.centerIn: parent
                                name: root.player && root.player.playbackState === MprisPlaybackState.Playing ? "pause" : "play_arrow"
                                size: 26
                                color: root.accentColor
                            }

                            MouseArea {
                                id: playPauseArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                enabled: parent.canUse
                                onClicked: {
                                    root.player.togglePlaying()
                                    if (collapseTimer.running)
                                        collapseTimer.restart()
                                }
                            }
                        }

                        Rectangle {
                            readonly property bool canUse: root.player && root.player.canGoNext

                            Layout.preferredWidth: 36
                            Layout.preferredHeight: 36
                            radius: width / 2
                            color: nextArea.containsMouse && canUse ? Theme.withAlpha(root.accentColor, 0.15) : "transparent"
                            opacity: canUse ? 1 : 0.35

                            DankIcon {
                                anchors.centerIn: parent
                                name: "skip_next"
                                size: 20
                                color: root.accentColor
                            }

                            MouseArea {
                                id: nextArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                enabled: parent.canUse
                                onClicked: {
                                    root.player.next()
                                    if (collapseTimer.running)
                                        collapseTimer.restart()
                                }
                            }
                        }

                        Item { Layout.fillWidth: true }
                    }
                }

                Text {
                    Layout.topMargin: Theme.spacingS
                    visible: root.player === null && root.currentPage === 0
                    opacity: root.player === null && root.currentPage === 0 ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    text: "No media playing"
                    color: Theme.outlineVariant
                    font.pixelSize: Theme.fontSizeSmall
                }

                // --- Settings page: quick toggles, Control Center launcher,
                // move handle. Swiped to via the header (see
                // headerSwipeHandler above).
                ColumnLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacingS
                    visible: root.currentPage === 2
                    opacity: root.currentPage === 2 ? 1 : 0
                    Behavior on opacity { enabled: !root._fullscreenActive; NumberAnimation { duration: 200; easing.type: Easing.OutQuad } }
                    spacing: Theme.spacingM

                    GridLayout {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignHCenter
                        columns: 4
                        columnSpacing: Theme.spacingM
                        rowSpacing: Theme.spacingS

                        QuickToggleButton {
                            iconName: "wifi"
                            label: "WiFi"
                            active: NetworkService.wifiEnabled
                            onActivated: {
                                if (NetworkService.networkStatus !== "ethernet" && !NetworkService.wifiToggling)
                                    NetworkService.toggleWifiRadio()
                            }
                        }
                        QuickToggleButton {
                            iconName: "bluetooth"
                            label: "Bluetooth"
                            active: BluetoothService.enabled
                            onActivated: {
                                if (BluetoothService.available && BluetoothService.adapter)
                                    BluetoothService.adapter.enabled = !BluetoothService.adapter.enabled
                            }
                        }
                        QuickToggleButton {
                            iconName: "do_not_disturb_on"
                            label: "DND"
                            active: SessionData.doNotDisturb
                            onActivated: SessionData.setDoNotDisturb(!SessionData.doNotDisturb)
                        }
                        QuickToggleButton {
                            iconName: "dark_mode"
                            label: "Night"
                            active: DisplayService.nightModeEnabled
                            onActivated: {
                                if (DisplayService.automationAvailable)
                                    DisplayService.toggleNightMode()
                            }
                        }
                    }

                    // Same slider DMS's own Control Center uses for volume —
                    // reused directly rather than reimplemented, so it stays
                    // visually/behaviorally consistent (drag, scroll-wheel,
                    // mute-on-click icon) with the rest of the shell.
                    AudioSliderRow {
                        Layout.fillWidth: true
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        height: 1
                        color: Theme.withAlpha("white", 0.08)
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.spacingM

                        // Drag anywhere on this to reposition the island —
                        // an explicit alternative to right-click-dragging
                        // the pill itself, which still works (it's built
                        // into the desktop-widget system DMS provides and
                        // isn't something a plugin can turn off) but is easy
                        // to trigger by accident and easy to miss now that
                        // the pill's reserved area shrinks down when compact.
                        Rectangle {
                            id: moveHandle
                            Layout.preferredWidth: 36
                            Layout.preferredHeight: 36
                            radius: width / 2
                            color: moveHandleDrag.active ? Theme.withAlpha(root.accentColor, 0.25) : Theme.withAlpha("white", 0.06)

                            DankIcon {
                                anchors.centerIn: parent
                                name: "open_with"
                                size: 20
                                color: moveHandleDrag.active ? root.accentColor : Theme.outlineVariant
                            }

                            DragHandler {
                                id: moveHandleDrag
                                target: null

                                property real startX: 0
                                property real startY: 0

                                onActiveChanged: {
                                    if (!root.instanceId || !root.screen)
                                        return
                                    const screenKey = SettingsData.getScreenDisplayName(root.screen)
                                    if (active) {
                                        const pos = root.instanceData?.positions?.[screenKey]
                                        startX = pos?.x ?? 0
                                        startY = pos?.y ?? 0
                                    } else {
                                        const newX = Math.round(startX + translation.x)
                                        const newY = Math.round(startY + translation.y)
                                        SettingsData.updateDesktopWidgetInstancePosition(root.instanceId, screenKey, {
                                            "x": newX,
                                            "y": newY
                                        })
                                    }
                                }
                            }

                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.SizeAllCursor
                                acceptedButtons: Qt.NoButton
                                hoverEnabled: true
                            }
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Drag to move"
                            color: Theme.outlineVariant
                            font.pixelSize: Theme.fontSizeSmall
                        }

                        // Opens DMS's own Process List modal (sortable
                        // CPU/RAM, kill/force kill) — see openProcessList.
                        Rectangle {
                            Layout.preferredWidth: 36
                            Layout.preferredHeight: 36
                            radius: width / 2
                            color: processListArea.containsMouse ? Theme.withAlpha(root.accentColor, 0.15) : "transparent"

                            DankIcon {
                                anchors.centerIn: parent
                                name: "analytics"
                                size: 20
                                color: root.accentColor
                            }

                            MouseArea {
                                id: processListArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: root.openProcessList()
                            }
                        }

                        // Opens DMS's own Control Center for everything not
                        // covered by the quick toggles above.
                        Rectangle {
                            Layout.preferredWidth: 36
                            Layout.preferredHeight: 36
                            radius: width / 2
                            color: controlCenterArea.containsMouse ? Theme.withAlpha(root.accentColor, 0.15) : "transparent"

                            DankIcon {
                                anchors.centerIn: parent
                                name: "settings"
                                size: 20
                                color: root.accentColor
                            }

                            MouseArea {
                                id: controlCenterArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: root.openControlCenter()
                            }
                        }
                    }
                }
            }
        }

        // Source picker dropdown, opened from sourceButton next to the track
        // title. Lives outside pill (which clips its own contents) so it can
        // float over whatever's below it — transport controls, the pill's
        // own bottom edge — without getting cut off or having to grow the
        // pill to make room. x/y are computed via mapToItem when the button
        // is clicked (see sourceButtonArea) rather than anchored, since
        // sourceButton is nested several Layouts deep inside pill and
        // anchors don't resolve correctly across that kind of gap.
        Rectangle {
            id: sourceMenu
            width: 200
            radius: Theme.cornerRadius
            color: Theme.withAlpha(Theme.surfaceContainer, root.bgOpacity)
            border.width: 1
            border.color: Theme.withAlpha(root.accentColor, 0.2)
            z: 50
            visible: root.sourceMenuOpen && root.showingMedia && root.hasSwitchableSources
            height: visible ? sourceMenuColumn.implicitHeight + Theme.spacingS * 2 : 0
            clip: true

            ColumnLayout {
                id: sourceMenuColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Theme.spacingS
                spacing: 2

                Repeater {
                    // All running players, marked to show which one is
                    // already selected, plus a Spotify launcher entry if
                    // Spotify isn't among them (see sourceMenuEntries).
                    model: root.sourceMenuEntries

                    delegate: Item {
                        id: sourceMenuItem
                        required property var modelData

                        readonly property bool isLauncher: !!modelData.isLauncher
                        readonly property bool isSelected: !isLauncher && modelData === root.player
                        readonly property bool isPlaying: !isLauncher && modelData.playbackState === MprisPlaybackState.Playing

                        Layout.fillWidth: true
                        implicitHeight: sourceMenuRow.implicitHeight

                        RowLayout {
                            id: sourceMenuRow
                            anchors.left: parent.left
                            anchors.right: parent.right
                            spacing: Theme.spacingS

                            DankCircularImage {
                                Layout.preferredWidth: 20
                                Layout.preferredHeight: 20
                                imageSource: ""
                                fallbackIcon: sourceMenuItem.modelData.desktopEntry || ""
                                fallbackText: (sourceMenuItem.modelData.identity || "?").charAt(0).toUpperCase()
                                opacity: sourceMenuItem.isLauncher ? 0.6 : 1
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 0

                                Text {
                                    Layout.fillWidth: true
                                    elide: Text.ElideRight
                                    text: sourceMenuItem.modelData.identity || "Unknown"
                                    color: sourceMenuItem.isSelected ? root.accentColor : "white"
                                    font.weight: sourceMenuItem.isSelected ? Font.Bold : Font.Normal
                                    opacity: sourceMenuItem.isLauncher ? 0.6 : 1
                                    font.pixelSize: Theme.fontSizeSmall
                                }

                                // What's loaded there — most useful for browsers,
                                // where "Firefox" alone doesn't say which tab/page
                                // it is, and multiple tabs can each register their
                                // own player with the identical generic identity.
                                // Shown regardless of play state (not just while
                                // playing) so paused tabs stay distinguishable too.
                                Text {
                                    Layout.fillWidth: true
                                    visible: text.length > 0
                                    elide: Text.ElideRight
                                    text: sourceMenuItem.isLauncher ? "" : (sourceMenuItem.modelData.trackTitle || "")
                                    color: Theme.outlineVariant
                                    font.pixelSize: Theme.fontSizeSmall - 1
                                }
                            }

                            // Which player is actually making sound right
                            // now — separate from isSelected, since the one
                            // shown in the pill isn't necessarily the one
                            // still playing in the background.
                            EqualizerIndicator {
                                visible: sourceMenuItem.isPlaying
                                playing: sourceMenuItem.isPlaying
                            }

                            Text {
                                visible: sourceMenuItem.isSelected || sourceMenuItem.isLauncher
                                text: sourceMenuItem.isSelected ? "✓" : "+"
                                color: root.accentColor
                                opacity: sourceMenuItem.isLauncher ? 0.6 : 1
                                font.pixelSize: Theme.fontSizeSmall
                            }
                        }

                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                if (sourceMenuItem.isLauncher)
                                    root.launchSpotify()
                                else
                                    root.selectPlayer(sourceMenuItem.modelData.dbusName)
                                root.sourceMenuOpen = false
                                if (collapseTimer.running)
                                    collapseTimer.restart()
                            }
                        }
                    }
                }
            }
        }

        // A fresh notification arriving while history or hover-media is
        // already showing surfaces here instead of taking over the main
        // pill (see _toastInSecondary) — same look and click behavior as
        // the main pill's own toast stack, just its own floating card below
        // it, and capped to the single newest notification to stay compact
        // since the main pill above it is already using most of the space.
        Rectangle {
            id: secondaryToast
            anchors.top: pill.bottom
            anchors.topMargin: Theme.spacingS
            anchors.horizontalCenter: pill.horizontalCenter
            width: pill.width
            radius: Theme.cornerRadius
            color: Theme.withAlpha(Theme.surfaceContainer, root.bgOpacity)
            clip: true
            visible: root._toastInSecondary && root.toastQueue.length > 0
            height: visible ? Math.max(50, secondaryToastColumn.implicitHeight + Theme.spacingM * 2) : 0

            Behavior on height {
                enabled: !root._fullscreenActive
                NumberAnimation { duration: 220; easing.type: Easing.OutExpo }
            }

            ColumnLayout {
                id: secondaryToastColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Theme.spacingM
                spacing: Theme.spacingXS

                Repeater {
                    model: root._toastInSecondary ? root.toastQueue.slice(0, 1) : []
                    delegate: ToastRow {}
                }

                Text {
                    Layout.fillWidth: true
                    visible: root.toastQueue.length > 1
                    text: "and " + (root.toastQueue.length - 1) + " more"
                    color: Theme.outlineVariant
                    font.pixelSize: Theme.fontSizeSmall
                    font.italic: true
                }
            }
        }
    }

    // Click-outside-to-collapse backdrop. Our own widget window is a small
    // fixed-size box (widgetWidth x widgetHeight) placed by the desktop
    // widget system, so it never sees clicks that land elsewhere on the
    // screen — a separate, independent fullscreen surface is the only way
    // to catch those. It sits on the wlr "Top" layer, one below the pill's
    // own "Overlay" layer (set via the plugin instance's showOnOverlay
    // config), so clicks on the visible pill still reach the pill itself
    // (topmost there) while clicks anywhere else on the screen — including
    // over other application windows — hit this backdrop instead and
    // collapse the panel, consuming that click like any dismissable popover.
    PanelWindow {
        id: outsideClickBackdrop
        screen: root.screen
        visible: root.expanded
        color: "transparent"

        WlrLayershell.namespace: "dms:desktop-widget:dankIsland:backdrop"
        WlrLayershell.layer: WlrLayer.Top
        WlrLayershell.exclusiveZone: -1
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

        anchors.top: true
        anchors.bottom: true
        anchors.left: true
        anchors.right: true

        MouseArea {
            anchors.fill: parent
            onClicked: root.collapseAll()
        }
    }
}
