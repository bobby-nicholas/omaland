import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Schema.js" as Schema
import "LuaConfig.js" as LuaConfig
import "Paths.js" as Paths

// Omaland — a GUI for the visual half of ~/.config/hypr/looknfeel.lua.
//
// One renderer feeds both paths, so they can't drift:
//   preview   hyprctl eval <body>   — instant, in memory, discarded by reload
//   persist   the same Lua spliced into looknfeel.lua / hyprland.lua, then
//             hyprctl reload
//
// `hyprctl keyword` is deliberately absent: Hyprland rejects it under the Lua
// parser ("keyword can't work with non-legacy parsers, use eval").
Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null

  readonly property string home: Quickshell.env("HOME")
  readonly property string readLua: Paths.fromUrl(Qt.resolvedUrl("read.lua"))
  readonly property string configPath: home + "/.config/hypr/looknfeel.lua"
  readonly property string windowsPath: home + "/.config/hypr/hyprland.lua"
  readonly property string stateHome: Quickshell.env("XDG_STATE_HOME") || (home + "/.local/state")
  readonly property string displayPath: LuaConfig.renderWindowsBody(overrides) !== ""
    ? "~/.config/hypr/looknfeel.lua + hyprland.lua"
    : "~/.config/hypr/looknfeel.lua"

  property bool opened: false

  property var overrides: ({})          // what the managed blocks set
  property var effective: ({})          // what Hyprland reports right now
  property var animationBaseline: []    // Omarchy's shipped animation set
  property bool animationsUnreadable: false  // the block has animations at no measurable speed
  property bool optionsRead: false      // Hyprland answered getoption at all
  property var hyprOptions: ({})        // enum choices Hyprland describes itself

  // Kept apart so reloading one file can't drop the other's keys.
  property var diskConfig: ({})
  property var diskWindows: ({})
  property int pendingSaves: 0

  // Omarchy's Appearance presets: which options its active toggles hold, the
  // default workspace layout, and whether Omarchy (4.5+) owns Full opacity.
  property var toggleLocks: ({})
  property string workspaceLayoutDefault: ""
  property bool omarchyOwnsOpacity: false
  property bool omarchyOpaque: false

  property int sectionIndex: 0
  property int cursorIndex: 0
  property string errorText: ""
  property string statusText: ""
  property bool previewPending: false
  property bool selfWrite: false

  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color accent: Commons.Color.accent
  property color scrim: Commons.Color.menu.scrim
  property string fontFamily: Style.font.menuFamily

  readonly property var section: Schema.SECTIONS[Math.max(0, Math.min(Schema.SECTIONS.length - 1, sectionIndex))]
  // A `needs` on a bool dims its row; a `needs` + `needsValue` on an enum drops
  // it, so the Layout section only ever shows the active engine's knobs instead
  // of three greyed-out sets.
  readonly property var rows: {
    var out = []
    for (var i = 0; i < section.items.length; i++) {
      var entry = section.items[i]
      if (entry.needsValue === undefined) { out.push(entry); continue }
      var dep = Schema.itemFor(entry.needs)
      if (!dep || String(valueFor(dep)) === String(entry.needsValue)) out.push(entry)
    }
    return out
  }
  readonly property int overrideCount: Object.keys(overrides).length
  readonly property bool sectionModified: {
    for (var i = 0; i < section.items.length; i++)
      if (isModified(section.items[i].key)) return true
    return false
  }

  // ------------------------------------------------------------- lifecycle

  function open(payloadJson) {
    root.opened = true
    configFile.reload()
    windowsFile.reload()
    defaultsFile.reload()
    layoutFile.reload()
    scanToggles()
    describeProc.running = true
    refresh()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    // The preview is already live, so a pending edit has to reach the file
    // rather than evaporating at the next reload.
    if (persistTimer.running) persistNow()
    root.opened = false
  }

  function dismiss() {
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide((root.manifest && root.manifest.id) || "omaland")
    else close()
  }

  function toggle() {
    if (root.opened) root.dismiss()
    else root.open("{}")
  }

  // ------------------------------------------------------------- reading

  function refresh() {
    var keys = Schema.queryKeys()
    var batch = []
    for (var i = 0; i < keys.length; i++) batch.push("getoption " + keys[i])
    readProc.command = ["hyprctl", "-j", "--batch", batch.join(" ; ")]
    readProc.running = true
  }

  function readOption(entry) {
    if (entry.int !== undefined) return entry.int
    if (entry.bool !== undefined) return entry.bool
    if (entry.float !== undefined) return entry.float
    if (entry.str !== undefined) return entry.str
    // A css gap reads back as "5 5 5 5". Omaland only writes uniform gaps, so
    // the first component is the one it can round-trip.
    if (entry.css !== undefined) {
      var parts = String(entry.css).match(/-?\d+(?:\.\d+)?/g) || []
      return parts.length > 0 ? Number(parts[0]) : 0
    }
    return undefined
  }

  function applyOptions(raw) {
    var next = {}
    var objects = String(raw || "").match(/\{[^{}]*\}/g) || []
    for (var i = 0; i < objects.length; i++) {
      try {
        var entry = JSON.parse(objects[i])
        if (!entry.option) continue
        var value = readOption(entry)
        if (value !== undefined) next[entry.option] = value
      } catch (e) {
      }
    }
    root.effective = next
    root.optionsRead = Object.keys(next).length > 0
  }

  // An option this Hyprland doesn't know comes back from getoption as an
  // error, not a value. Writing it would only earn a config error.
  function supported(item) {
    return item.synthetic === true || !root.optionsRead || root.effective[item.key] !== undefined
  }

  function optionsFor(item) {
    return root.hyprOptions[item.key] || item.options || []
  }

  // --------------------------------------------------------------- values

  // An Appearance preset loads after looknfeel.lua, so an option it sets can't
  // be changed from here; the row shows the live value and where it's held.
  function lockFor(key) {
    if (root.toggleLocks[key] !== undefined) return Schema.toggleLabel(root.toggleLocks[key])
    if (key === "general:layout" && root.workspaceLayoutDefault !== ""
        && root.workspaceLayoutDefault !== "floating") return Schema.WORKSPACE_LAYOUT_LOCK
    return ""
  }

  // On 4.5 Full opacity is Omarchy's own Opaque mode, driven through its
  // command: Omarchy loads it before floating workspaces pin their windows, an
  // ordering a rule at the end of hyprland.lua can't keep.
  function handsOff(item) {
    return item.key === Schema.OPAQUE_WINDOWS_KEY && root.omarchyOwnsOpacity
  }

  function descriptionFor(item) {
    if (!supported(item) && item.since) return "Needs Hyprland " + item.since + " or later."
    if (handsOff(item) && item.handoffDescription) return item.handoffDescription
    return item.description
  }

  function isModified(key) {
    if (key === Schema.OPAQUE_WINDOWS_KEY && root.omarchyOwnsOpacity) return false
    return root.overrides[key] !== undefined
  }

  function valueFor(item) {
    if (handsOff(item)) return root.omarchyOpaque
    if (lockFor(item.key) !== "" && root.effective[item.key] !== undefined) return root.effective[item.key]
    if (root.overrides[item.key] !== undefined) return root.overrides[item.key]
    if (root.effective[item.key] !== undefined) return root.effective[item.key]
    if (item.fallback !== undefined) return item.fallback
    if (item.type === "bool") return false
    // An enum must never fall back to a number — it would be written out as an
    // option name that doesn't exist.
    if (item.type === "enum") {
      var choices = optionsFor(item)
      return choices.length > 0 ? choices[0].value : ""
    }
    return 0
  }

  function isAvailable(item) {
    if (item.key === Schema.ANIMATION_SPEED_KEY && root.animationsUnreadable) return false
    if (lockFor(item.key) !== "") return false
    if (!supported(item)) return false
    if (item.type === "enum" && optionsFor(item).length === 0) return false
    if (!item.needs || item.needsValue !== undefined) return true
    var dep = Schema.itemFor(item.needs)
    return dep ? valueFor(dep) === true : true
  }

  function setValue(item, value, commit) {
    if (handsOff(item)) {
      root.omarchyOpaque = value === true
      transparencyProc.command = ["omarchy-hyprland-window-transparency", value === true ? "opaque" : "transparent"]
      transparencyProc.running = true
      return
    }

    // Switching a synthetic toggle back to its default isn't a value, it's the
    // absence of one: drop the key so the default's Lua (or lack of it) returns.
    if (item.synthetic && item.type === "bool" && value === (item.fallback === true)) {
      resetKeys([item.key])
      return
    }

    var next = {}
    for (var k in root.overrides) next[k] = root.overrides[k]
    next[item.key] = Schema.quantize(item, value)
    root.overrides = next

    livePreview()
    if (commit) persistTimer.restart()
  }

  // Dropping a key can't be previewed — Hyprland has no "unset this" — so the
  // only route back to a default is to write the file and reload from it.
  function resetKeys(keys) {
    var next = {}
    for (var k in root.overrides) next[k] = root.overrides[k]
    for (var i = 0; i < keys.length; i++) delete next[keys[i]]
    root.overrides = next
    persistNow()
  }

  function resetSection() {
    var keys = []
    for (var i = 0; i < root.section.items.length; i++) keys.push(root.section.items[i].key)
    resetKeys(keys)
  }

  function resetAll() {
    root.overrides = ({})
    persistNow()
  }

  // --------------------------------------------------------------- writing

  function livePreview() {
    var body = LuaConfig.renderPreview(root.overrides)
    if (!body) return
    // One eval in flight at a time with the newest state queued behind it, so
    // a slider drag can't outrun hyprctl.
    if (evalProc.running) { root.previewPending = true; return }
    evalProc.command = ["hyprctl", "eval", body]
    evalProc.running = true
  }

  // The shell mirrors decoration:rounding and general:gaps_out into Style for
  // the menu, notifications and every panel. Since Omarchy 4.5 it re-reads them
  // on Hyprland's configreloaded event, which covers a save but not a preview:
  // `hyprctl eval` doesn't fire it. Earlier versions only re-read at startup
  // and on a theme change. Undocumented surface, so a missing method leaves the
  // shell stale rather than throwing.
  function syncShellStyle() {
    if (typeof Style.scheduleRefresh === "function") Style.scheduleRefresh()
  }

  function adoptDisk() {
    var out = {}
    for (var k in root.diskConfig) out[k] = root.diskConfig[k]
    for (var j in root.diskWindows) out[j] = root.diskWindows[j]
    if (root.omarchyOwnsOpacity) delete out[Schema.OPAQUE_WINDOWS_KEY]
    root.overrides = out
  }

  function persistNow() {
    persistTimer.stop()

    var configCurrent = configFile.text()
    var windowsCurrent = windowsFile.text()
    // Rewriting the block drops animations whose multiplier couldn't be
    // measured, so it waits until it can be rather than losing them.
    if (root.animationsUnreadable) {
      root.errorText = "Couldn't read Omarchy's animations, so nothing was saved: your animation speed would be lost."
      return
    }
    var configNext = LuaConfig.applyBlock(configCurrent, LuaConfig.renderConfigBody(root.overrides))
    var windowsNext = LuaConfig.applyBlock(windowsCurrent, LuaConfig.renderWindowsBody(root.overrides))

    var writeConfig = configNext !== configCurrent
    var writeWindows = windowsNext !== windowsCurrent

    if (!writeConfig && !writeWindows) {
      reloadProc.running = true
      return
    }

    root.pendingSaves = (writeConfig ? 1 : 0) + (writeWindows ? 1 : 0)
    root.statusText = "Saving…"
    root.selfWrite = true
    if (writeConfig) configFile.setText(configNext)
    if (writeWindows) windowsFile.setText(windowsNext)
  }

  // Reload only once both files have landed, so Hyprland never reads a
  // half-written pair.
  function noteSaved() {
    root.pendingSaves = Math.max(0, root.pendingSaves - 1)
    if (root.pendingSaves > 0) return
    root.selfWrite = false
    reloadProc.running = true
  }

  function noteSaveFailed(which) {
    root.pendingSaves = 0
    root.selfWrite = false
    root.statusText = ""
    root.errorText = "Could not write " + which
  }

  // ------------------------------------------------------------- keyboard

  function moveCursor(delta) {
    var count = root.rows.length
    if (count === 0) return
    root.cursorIndex = (root.cursorIndex + delta + count) % count
    rows.positionViewAtIndex(root.cursorIndex, ListView.Contain)
  }

  function moveSection(delta) {
    var count = Schema.SECTIONS.length
    root.sectionIndex = (root.sectionIndex + delta + count) % count
    root.cursorIndex = 0
    rows.positionViewAtIndex(0, ListView.Beginning)
  }

  function cursorItem() {
    if (root.cursorIndex < 0 || root.cursorIndex >= root.rows.length) return null
    return root.rows[root.cursorIndex]
  }

  function nudge(direction) {
    var item = cursorItem()
    if (!item || !isAvailable(item)) return
    var value = valueFor(item)

    if (item.type === "bool") {
      setValue(item, direction > 0, true)
      return
    }
    if (item.type === "enum") {
      var options = optionsFor(item)
      if (options.length === 0) return
      var at = 0
      for (var i = 0; i < options.length; i++)
        if (String(options[i].value) === String(value)) at = i
      setValue(item, options[(at + direction + options.length) % options.length].value, true)
      return
    }
    var step = item.step === undefined ? 1 : item.step
    var min = Math.min(item.min, Number(value))
    var max = Math.max(item.max, Number(value))
    setValue(item, Math.max(min, Math.min(max, Number(value) + step * direction)), true)
  }

  function activateCursor() {
    var item = cursorItem()
    if (!item || !isAvailable(item)) return
    if (item.type === "bool") setValue(item, valueFor(item) !== true, true)
    else if (item.type === "enum") nudge(1)
  }

  function resetCursor() {
    var item = cursorItem()
    if (item && isModified(item.key)) resetKeys([item.key])
  }

  // ------------------------------------------------------------- processes

  // Hand a managed block to read.lua, which runs it against recording stubs
  // and reports what it set. An empty block skips the subprocess.
  function readBlock(text, reader) {
    var body = LuaConfig.splitBlock(text).body
    if (body.replace(/\s/g, "") === "") {
      reader.apply("")
      return
    }
    reader.command = ["lua", root.readLua, "-e", body]
    reader.running = true
  }

  Process {
    id: configReader
    function apply(out) {
      var read = LuaConfig.parseHarness(out)
      var next = read.overrides
      var speed = read.animationSpeed !== undefined ? read.animationSpeed
        : LuaConfig.animationSpeedFrom(read.animations, root.animationBaseline)
      if (speed !== undefined) next[Schema.ANIMATION_SPEED_KEY] = speed
      root.animationsUnreadable = speed === undefined && read.animations.length > 0
      root.diskConfig = next
      root.adoptDisk()
    }
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: configReader.apply(text) }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (String(text || "").trim() !== "") root.errorText = "looknfeel.lua: " + String(text).trim()
    }
  }

  Process {
    id: windowsReader
    function apply(out) {
      var read = LuaConfig.parseHarness(out)
      var next = {}
      if (read.opaque) next[Schema.OPAQUE_WINDOWS_KEY] = true
      if (read.mediaTagged && !read.mediaOverride) next[Schema.OPAQUE_MEDIA_KEY] = false
      root.diskWindows = next
      root.adoptDisk()
    }
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: windowsReader.apply(text) }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (String(text || "").trim() !== "") root.errorText = "hyprland.lua: " + String(text).trim()
    }
  }

  // Omarchy's shipped animation set: only what a block from before
  // LuaConfig.SPEED_GLOBAL is measured against.
  Process {
    id: baselineReader
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.animationBaseline = LuaConfig.parseHarness(text).animations
        // The block was parsed before the baseline landed, so its multiplier
        // could not be measured yet.
        configFile.reload()
      }
    }
  }

  // Choices Hyprland lists for its own enums, read rather than copied here.
  Process {
    id: describeProc
    command: ["hyprctl", "-j", "descriptions"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var next = {}
        var items = Schema.allItems()
        for (var i = 0; i < items.length; i++) {
          if (items[i].optionsFrom !== "hyprland") continue
          var choices = Schema.hyprlandOptions(text, items[i].key)
          if (choices.length > 0) next[items[i].key] = choices
        }
        root.hyprOptions = next
      }
    }
  }

  Process {
    id: readProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyOptions(text)
    }
  }

  Process {
    id: evalProc
    onExited: {
      root.syncShellStyle()
      if (!root.previewPending) return
      root.previewPending = false
      Qt.callLater(root.livePreview)
    }
  }

  Process {
    id: reloadProc
    command: ["hyprctl", "reload"]
    onExited: {
      errorsProc.running = true
      root.refresh()
      root.scanToggles()
      root.syncShellStyle()
    }
  }

  // Runs Omarchy's own copy of each toggle the user has switched on through
  // read.lua, so what a preset holds comes from the preset — never from a list
  // kept here. Only names Omarchy ships are run, and only its shipped copies:
  // the state directory has held generated files Omarchy itself refuses to
  // load as code.
  function scanToggles() {
    toggleScan.running = true
  }

  Process {
    id: toggleScan
    command: ["bash", "-c",
        'for f in "$2"/*.lua; do [ -f "$f" ] && printf "shipped\t%s\n" "$(basename "$f" .lua)"; done\n'
      + 'for f in "$1"/*.lua; do\n'
      + '  name=$(basename "$f" .lua); shipped="$2/$name.lua"\n'
      + '  [ -f "$f" ] && [ -f "$shipped" ] || continue\n'
      + '  printf "active\t%s\n" "$name"\n'
      + '  if ! out=$(lua "$3" "$shipped" 2>&1); then\n'
      + '    printf "error\t%s\t%s\n" "$name" "$(printf "%s" "$out" | head -n 1 | tr "\t" " ")"\n'
      + '  elif [ -n "$out" ]; then printf "%s\n" "$out"; fi\n'
      + 'done\n',
      "bash", root.stateHome + "/omarchy/toggles/hypr", root.omarchyPath + "/default/hypr/toggles", root.readLua]
    environment: ({ OMARCHY_PATH: root.omarchyPath })
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var scan = LuaConfig.parseToggles(text)
        root.toggleLocks = scan.locks
        // A preset that can't be read can't lock its rows, which would then
        // look editable while it overrides them; say so rather than hide it.
        if (scan.errors.length > 0)
          root.errorText = "Couldn't read " + Schema.toggleLabel(scan.errors[0].name) + ": " + scan.errors[0].message
        root.omarchyOpaque = scan.active.indexOf("window-opaque") !== -1
        var owns = scan.shipped.indexOf("window-opaque") !== -1
        if (owns !== root.omarchyOwnsOpacity) {
          root.omarchyOwnsOpacity = owns
          root.adoptDisk()
        }
      }
    }
  }

  // Omarchy's command reloads Hyprland itself, and restarts the terminals so
  // their glass follows.
  Process {
    id: transparencyProc
    onExited: {
      root.scanToggles()
      root.refresh()
    }
  }

  // Lua config errors surface at load time, not write time, so this is what
  // turns "Omaland wrote something" into "Hyprland accepted it".
  Process {
    id: errorsProc
    command: ["hyprctl", "configerrors"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var out = String(text || "").trim()
        root.errorText = (out === "" || out === "no errors") ? "" : out
        if (root.errorText === "") root.statusText = "Saved"
      }
    }
  }

  Timer {
    id: persistTimer
    interval: 450
    onTriggered: root.persistNow()
  }

  Timer {
    id: statusClear
    interval: 1800
    running: root.statusText === "Saved"
    onTriggered: root.statusText = ""
  }

  FileView {
    id: configFile
    path: root.configPath
    atomicWrites: true
    printErrors: false
    watchChanges: true
    onLoaded: root.readBlock(text(), configReader)
    onLoadFailed: { root.diskConfig = ({}); root.adoptDisk() }
    // Chained, not fired alongside the write: the reload must read the new
    // bytes rather than race them.
    onSaved: root.noteSaved()
    onSaveFailed: root.noteSaveFailed("~/.config/hypr/looknfeel.lua")
    // Adopt an external edit rather than overwriting it from a stale copy —
    // but never mid-edit, or a re-read would yank a slider out from under the
    // user.
    onFileChanged: {
      if (root.selfWrite || persistTimer.running) return
      reload()
    }
  }

  FileView {
    id: windowsFile
    path: root.windowsPath
    atomicWrites: true
    printErrors: false
    watchChanges: true
    onLoaded: root.readBlock(text(), windowsReader)
    onLoadFailed: { root.diskWindows = ({}); root.adoptDisk() }
    onSaved: root.noteSaved()
    onSaveFailed: root.noteSaveFailed("~/.config/hypr/hyprland.lua")
    onFileChanged: {
      if (root.selfWrite || persistTimer.running) return
      reload()
    }
  }

  FileView {
    id: layoutFile
    path: root.stateHome + "/omarchy/workspace-layouts/default.lua"
    printErrors: false
    watchChanges: true
    onLoaded: root.workspaceLayoutDefault = LuaConfig.workspaceLayoutDefault(text())
    onLoadFailed: root.workspaceLayoutDefault = ""
    onFileChanged: reload()
  }

  FileView {
    id: defaultsFile
    path: root.omarchyPath + "/default/hypr/looknfeel.lua"
    printErrors: false
    // Run the packaged file directly rather than its text: it is Omarchy's own
    // and only needs reading once.
    onLoaded: {
      baselineReader.command = ["lua", root.readLua, path]
      baselineReader.running = true
    }
  }

  // ------------------------------------------------------------------- UI

  PanelWindow {
    id: window
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.namespace: "omaland"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive

    Rectangle {
      anchors.fill: parent
      color: root.scrim

      MouseArea {
        anchors.fill: parent
        onClicked: root.dismiss()
      }
    }

    BorderSurface {
      id: card
      anchors.centerIn: parent
      width: Math.min(Style.space(780), window.width - Style.gapsOut * 4)
      height: Math.min(Style.space(620), window.height - Style.gapsOut * 4)
      radius: Style.cornerRadius
      color: root.background
      borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(2)))
      padding: Style.spacing.panelPadding

      MouseArea { anchors.fill: parent; onClicked: {} }

      Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true

        Keys.onPressed: function(event) {
          // hjkl mirrors the arrows, but only unmodified, so Ctrl+L and friends
          // stay available to the compositor.
          var vim = !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))

          if (event.key === Qt.Key_Escape) { root.dismiss(); event.accepted = true }
          else if (event.key === Qt.Key_Down || (vim && event.key === Qt.Key_J)) {
            root.moveCursor(1); event.accepted = true
          }
          else if (event.key === Qt.Key_Up || (vim && event.key === Qt.Key_K)) {
            root.moveCursor(-1); event.accepted = true
          }
          else if (event.key === Qt.Key_Right || (vim && event.key === Qt.Key_L)) {
            root.nudge(1); event.accepted = true
          }
          else if (event.key === Qt.Key_Left || (vim && event.key === Qt.Key_H)) {
            root.nudge(-1); event.accepted = true
          }
          // Back-tab arrives as Key_Backtab or as a shifted Key_Tab depending
          // on compositor and keymap.
          else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
            var back = event.key === Qt.Key_Backtab || (event.modifiers & Qt.ShiftModifier)
            root.moveSection(back ? -1 : 1)
            event.accepted = true
          }
          else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter
                   || event.key === Qt.Key_Space) { root.activateCursor(); event.accepted = true }
          else if (event.key === Qt.Key_Backspace || event.key === Qt.Key_Delete) {
            root.resetCursor(); event.accepted = true
          }
        }
      }

      ColumnLayout {
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset
        spacing: Style.spacing.panelGap

        Item {
          Layout.fillWidth: true
          Layout.preferredHeight: Math.max(titleBlock.implicitHeight, headerActions.implicitHeight)

          Column {
            id: titleBlock
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.spacing.xxs

            Text {
              text: "Omaland"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
              font.bold: true
            }

            Text {
              text: root.displayPath
              color: Qt.darker(root.foreground, 1.6)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          Row {
            id: headerActions
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.spacing.lg

            Text {
              text: root.overrideCount === 0
                ? "Following Omarchy defaults"
                : root.overrideCount + (root.overrideCount === 1 ? " override" : " overrides")
              color: root.overrideCount === 0 ? Qt.darker(root.foreground, 1.6) : root.accent
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              anchors.verticalCenter: parent.verticalCenter
            }

            Button {
              text: "Reset all"
              enabled: root.overrideCount > 0
              opacity: enabled ? 1 : 0.4
              bordered: true
              foreground: root.foreground
              accent: root.accent
              fontFamily: root.fontFamily
              anchors.verticalCenter: parent.verticalCenter
              onClicked: root.resetAll()
            }

            PanelActionButton {
              iconText: "󰅖"
              tooltipText: "Close  ·  Esc"
              foreground: root.foreground
              anchors.verticalCenter: parent.verticalCenter
              onClicked: root.dismiss()
            }
          }
        }

        PanelSeparator { foreground: root.foreground; Layout.fillWidth: true }

        RowLayout {
          Layout.fillWidth: true
          Layout.fillHeight: true
          spacing: Style.spacing.panelGap

          Column {
            id: rail
            Layout.preferredWidth: Style.space(150)
            Layout.alignment: Qt.AlignTop
            spacing: Style.spacing.xs

            Repeater {
              model: Schema.SECTIONS

              Button {
                required property var modelData
                required property int index
                readonly property bool touched: {
                  for (var i = 0; i < modelData.items.length; i++)
                    if (root.isModified(modelData.items[i].key)) return true
                  return false
                }

                width: rail.width
                text: modelData.title + (touched ? "  ·" : "")
                iconText: modelData.icon
                leftAlign: true
                selected: root.sectionIndex === index
                foreground: root.foreground
                accent: root.accent
                fontFamily: root.fontFamily
                onClicked: {
                  root.sectionIndex = index
                  root.cursorIndex = 0
                }
              }
            }
          }

          Rectangle {
            Layout.preferredWidth: 1
            Layout.fillHeight: true
            color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
          }

          ColumnLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: Style.spacing.sm

            Item {
              Layout.fillWidth: true
              Layout.preferredHeight: sectionBlurb.implicitHeight + Style.spacing.md

              Text {
                id: sectionBlurb
                anchors.left: parent.left
                anchors.right: sectionReset.left
                anchors.rightMargin: Style.spacing.lg
                anchors.verticalCenter: parent.verticalCenter
                text: root.section.blurb
                color: Qt.darker(root.foreground, 1.55)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              PanelActionButton {
                id: sectionReset
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                iconText: "󰕌"
                tooltipText: "Reset this section"
                foreground: root.foreground
                visible: root.sectionModified
                onClicked: root.resetSection()
              }
            }

            PanelSeparator { foreground: root.foreground; Layout.fillWidth: true }

            ListView {
              id: rows
              Layout.fillWidth: true
              Layout.fillHeight: true
              clip: true
              model: root.rows
              boundsBehavior: Flickable.StopAtBounds
              currentIndex: root.cursorIndex
              onModelChanged: root.cursorIndex = 0

              delegate: OptionRow {
                required property var modelData
                required property int index

                width: rows.width - Style.spacing.xxl
                item: modelData
                value: root.valueFor(modelData)
                modified: root.isModified(modelData.key)
                available: root.isAvailable(modelData)
                description: root.descriptionFor(modelData)
                options: root.optionsFor(modelData)
                lockedBy: root.lockFor(modelData.key)
                hasCursor: root.cursorIndex === index
                foreground: root.foreground
                accent: root.accent
                fontFamily: root.fontFamily
                onEdited: function(v) { root.setValue(modelData, v, false) }
                onCommitted: function(v) { root.setValue(modelData, v, true) }
                onReset: root.resetKeys([modelData.key])
                onFocusRequested: root.cursorIndex = index
              }

              Rectangle {
                anchors.right: parent.right
                width: Style.space(3)
                radius: width / 2
                color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.25)
                visible: rows.contentHeight > rows.height
                height: Math.max(Style.space(24),
                                 rows.height * (rows.height / Math.max(1, rows.contentHeight)))
                y: (rows.height - height)
                   * (rows.contentY / Math.max(1, rows.contentHeight - rows.height))
              }
            }
          }
        }

        PanelSeparator { foreground: root.foreground; Layout.fillWidth: true }

        Item {
          id: footer
          Layout.fillWidth: true
          Layout.preferredHeight: footerText.implicitHeight + Style.spacing.md

          Text {
            id: footerText
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: {
              if (root.errorText !== "") return root.errorText
              if (root.statusText !== "") return root.statusText
              return "↑↓ kj row · ←→ hl adjust · Tab section · Backspace reset · Esc close"
                + "   —   border colors stay with your theme"
            }
            color: root.errorText !== "" ? Commons.Color.urgent : Qt.darker(root.foreground, 1.6)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            maximumLineCount: 2
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }

  IpcHandler {
    target: "omaland"
    function open(): void { root.open("{}") }
    function close(): void { root.dismiss() }
    function toggle(): void { root.toggle() }
  }
}
