// Pure-JS tests for the two library files. QML's `.pragma library` header is
// stripped so node can evaluate them; nothing else about the modules changes.
//
//   node test/run.js

const fs = require("fs")
const path = require("path")
const { execFileSync } = require("child_process")

const root = path.join(__dirname, "..")

function load(file, exports) {
  const src = fs.readFileSync(path.join(root, file), "utf8").replace(".pragma library", "")
  const module = {}
  new Function("__exports", src + "\n;Object.assign(__exports, {" + exports.join(",") + "});")(module)
  return module
}

const Schema = load("Schema.js", [
  "SECTIONS", "ANIMATION_SPEED_KEY", "allItems", "itemFor", "queryKeys", "quantize", "toggleLabel",
  "hyprlandOptions"
])
const Lua = load("LuaConfig.js", [
  "renderBlock", "renderConfigBody", "renderWindowsBody", "renderPreview",
  "parseHarness", "animationSpeedFrom", "applyBlock", "splitBlock",
  "lowersOpacity", "migrateWindowsBlock", "parseToggles", "workspaceLayoutDefault",
  "renderAnimations", "hasLegacyAnimations", "migrateAnimationsBlock", "SPEED_GLOBAL"
])

let failures = 0
function check(name, condition, detail) {
  if (condition) {
    console.log("  ok   " + name)
  } else {
    failures++
    console.log("  FAIL " + name + (detail === undefined ? "" : "  → " + detail))
  }
}
// Key order is not part of the contract — the managed block groups keys the way
// a person would write them, not the order they were set — so compare plain
// objects by sorted key.
function stable(value) {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return JSON.stringify(value)
  return JSON.stringify(Object.keys(value).sort().map(function(k) { return [k, value[k]] }))
}
function eq(name, actual, expected) {
  check(name, stable(actual) === stable(expected),
        "got " + JSON.stringify(actual) + ", want " + JSON.stringify(expected))
}

// Exercises read.lua for real rather than mocking it — it is the parser now.
function readSource(source) {
  return Lua.parseHarness(
    execFileSync("lua", [path.join(root, "read.lua"), "-e", source],
                 { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }))
}
function readFile(file) {
  return Lua.parseHarness(
    execFileSync("lua", [path.join(root, "read.lua"), file],
                 { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }))
}
function readBlock(text) {
  return readSource(Lua.splitBlock(text).body)
}
function rawRead(source) {
  return execFileSync("lua", [path.join(root, "read.lua"), "-e", source],
                      { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] })
}

const OMARCHY = process.env.OMARCHY_PATH || "/usr/share/omarchy"
const defaultsPath = OMARCHY + "/default/hypr/looknfeel.lua"
const baseline = fs.existsSync(defaultsPath) ? readFile(defaultsPath).animations : []

console.log("\nSchema")

// Regression: the numeric guard used to run before the type dispatch, so
// Number("dwindle") → NaN → 0. Hyprland then accepted a layout literally named
// "0" without reporting a config error, silently breaking tiling.
const layout = Schema.itemFor("general:layout")
eq("enum keeps its name", Schema.quantize(layout, "dwindle"), "dwindle")
eq("enum never degrades to a number", Schema.quantize(layout, "scrolling"), "scrolling")

const rounding = Schema.itemFor("decoration:rounding")
eq("int rounds", Schema.quantize(rounding, 11.6), 12)

const noise = Schema.itemFor("decoration:blur:noise")
eq("float honours decimals", Schema.quantize(noise, 0.0123456), 0.012)
eq("float drops binary dust", Schema.quantize(Schema.itemFor("decoration:blur:vibrancy"), 0.7300000000000001), 0.73)

const dim = Schema.itemFor("decoration:dim_inactive")
eq("bool stays strict", Schema.quantize(dim, "yes"), false)
eq("bool true", Schema.quantize(dim, true), true)

check("every item has a unique key", (function() {
  const seen = {}
  return Schema.allItems().every(function(i) {
    if (seen[i.key]) return false
    seen[i.key] = true
    return true
  })
})())

// A plain `needs` dims the row and must name a bool; `needs` + `needsValue`
// hides it and must name an enum that actually offers that value.
check("every plain `needs` points at a real bool", Schema.allItems().every(function(i) {
  if (!i.needs || i.needsValue !== undefined) return true
  const dep = Schema.itemFor(i.needs)
  return dep && dep.type === "bool"
}))
check("every `needsValue` names a real option of a real enum", Schema.allItems().every(function(i) {
  if (i.needsValue === undefined) return true
  const dep = Schema.itemFor(i.needs)
  if (!dep || dep.type !== "enum") return false
  return (dep.options || []).some(function(o) { return String(o.value) === String(i.needsValue) })
}))

const forceSplit = Schema.itemFor("dwindle:force_split")
eq("numeric enum stays a number", Schema.quantize(forceSplit, "2"), 2)

// Hyprland 0.57's blur styles: the choices come from Hyprland, not from here.
const descriptions = JSON.stringify([
  { name: "decoration:blur:size", map: null },
  { name: "decoration:blur:variant", map: [{ haze: 10 }, { heat_shimmer: 7 }, { frost: 1 }, { kawase: 0 }] }
])
eq("an enum's choices are read from Hyprland's own description",
   Schema.hyprlandOptions(descriptions, "decoration:blur:variant"),
   [{ value: 0, label: "Kawase" }, { value: 1, label: "Frost" }, { value: 7, label: "Heat shimmer" }, { value: 10, label: "Haze" }])
eq("an option with no map has no choices", Schema.hyprlandOptions(descriptions, "decoration:blur:size"), [])
eq("unreadable descriptions give no choices", Schema.hyprlandOptions("no such thing", "decoration:blur:variant"), [])
const variant = Schema.itemFor("decoration:blur:variant")
check("the blur style keeps no list of its own", variant.optionsFrom === "hyprland" && variant.options.length === 0)
check("the blur style writes Hyprland's number", Lua.renderConfigBody({ "decoration:blur:variant": Schema.quantize(variant, "8") })
      .indexOf("variant = 8") !== -1)
check("options newer than 0.56 say which Hyprland they need", ["decoration:blur:variant", "decoration:blur:proportional",
      "decoration:wobble:enabled", "decoration:wobble:intensity"].every(function(k) { return Schema.itemFor(k).since === "0.57" }))
check("numeric enum renders unquoted",
      Lua.renderConfigBody({ "dwindle:force_split": 2 }).indexOf("force_split = 2,") !== -1)
eq("numeric enum round trips",
   readBlock(Lua.applyBlock("", Lua.renderConfigBody({ "dwindle:force_split": 0 }))).overrides["dwindle:force_split"], 0)
check("string enums still quote",
      Lua.renderConfigBody({ "master:orientation": "top" }).indexOf('orientation = "top"') !== -1)

// hyprctl is asked only about real options; synthetics are backed by emitted
// Lua and must stay out of the getoption batch.
eq("synthetic keys are excluded from the hyprctl batch",
   Schema.allItems().filter(function(i) { return i.synthetic }).map(function(i) { return i.key }).sort(),
   ["omaland:animation_speed", "omaland:opaque_media", "omaland:opaque_windows"])
check("every non-synthetic key is queried",
      Schema.queryKeys().every(function(k) { return k.indexOf("omaland:") !== 0 }))
eq("queryKeys covers exactly the real options",
   Schema.queryKeys().length, Schema.allItems().length - 3)

// Hyprland spells colors as a `col` path segment (general:col:active_border,
// group:groupbar:col:active) or a segment containing "color"
// (decoration:shadow:color, group:groupbar:text_color). Matched per segment so
// scrolling:column_width isn't a false positive.
check("no color options are exposed", Schema.allItems().every(function(i) {
  return i.key.split(":").every(function(seg) {
    return seg !== "col" && seg.indexOf("color") === -1
  })
}))

console.log("\nLua rendering")

const overrides = {
  "general:gaps_in": 8,
  "general:border_size": 3,
  "general:layout": "scrolling",
  "decoration:rounding": 12,
  "decoration:blur:enabled": true,
  "decoration:blur:size": 6,
  "decoration:blur:noise": 0.015,
  "decoration:shadow:sharp": false
}

const body = Lua.renderConfigBody(overrides)
check("enum renders as a quoted Lua string", body.indexOf('layout = "scrolling"') !== -1, body)
check("booleans render bare", body.indexOf("enabled = true") !== -1)
check("nested tables nest", /blur = \{[\s\S]*size = 6/.test(body))

eq("empty override set renders nothing", Lua.renderConfigBody({}), "")

const opaque = Lua.renderWindowsBody({ "omaland:opaque_windows": true })
check("opaque toggle uses Omarchy's o.window helper",
      /o\.window\("\.\*", \{ opacity = "1 1" \}\)/.test(opaque), opaque)
check("opaque rule is detected by the harness", readSource(opaque).opaque === true)
check("a plain config block is not read as opaque", readSource("hl.config({ general = { gaps_in = 1 } })").opaque === false)
eq("opaque toggle off emits nothing", Lua.renderWindowsBody({ "omaland:opaque_windows": false }), "")
eq("window rules stay out of the looknfeel body",
   Lua.renderConfigBody({ "omaland:opaque_windows": true }), "")
eq("config settings stay out of the hyprland body",
   Lua.renderWindowsBody({ "decoration:rounding": 12 }), "")
console.log("\nMedia opacity")

// The sliders multiply into every window, so Omarchy's media exemptions only
// hold while they sit at 1. The rules follow Omarchy's own tags, never a list.
const dimmed = { "decoration:inactive_opacity": 0.9 }
const media = Lua.renderWindowsBody(dimmed)
check("a lowered slider brings the media rules", media.indexOf("omaland-opaque") !== -1, media)
check("media rules follow Omarchy's opt-out tag",
      media.indexOf('o.window({ tag = "negative:default-opacity" }, { tag = "+omaland-opaque" })') !== -1, media)
check("browsers are handed back to their own translucency",
      media.indexOf('{ tag = "chromium-based-browser" }, { tag = "-omaland-opaque" }') !== -1
      && media.indexOf('{ tag = "firefox-based-browser" }, { tag = "-omaland-opaque" }') !== -1, media)
check("media opacity ignores the globals",
      media.indexOf('{ tag = "omaland-opaque" }, { opacity = "1 override 1 override 1 override" }') !== -1, media)
check("no app is named — nothing to go stale", !/class|mpv|youtube|steam/i.test(media), media)
eq("sliders at 1 write no media rules",
   Lua.renderWindowsBody({ "decoration:inactive_opacity": 1, "decoration:active_opacity": 1 }), "")
const mediaOff = Lua.renderWindowsBody({ "decoration:inactive_opacity": 0.9, "omaland:opaque_media": false })
check("switched off drops the override", mediaOff.indexOf("override") === -1, mediaOff)
check("switched off keeps the tagging, so off is on disk", mediaOff.indexOf("+omaland-opaque") !== -1, mediaOff)
check("off is remembered with the sliders at 1",
      Lua.renderWindowsBody({ "omaland:opaque_media": false }).indexOf("+omaland-opaque") !== -1)
eq("the switch stays out of the looknfeel body",
   Lua.renderConfigBody({ "omaland:opaque_media": false }), "")
check("the tag is cleared from every window before it's handed out",
      media.indexOf('o.window(".*", { tag = "-omaland-opaque" })') === 0, media)
check("the block asks Omarchy which model it runs, at load time",
      media.indexOf("if o.transparent_window then") !== -1, media)
check("on 4.5 it follows the transparent-window tag",
      rawRead("o.transparent_window = function() end\n" + media).indexOf("tag:negative:transparent-window\t+omaland-opaque") !== -1)
// read.lua answers for any helper it has no stub for, so o.transparent_window
// reads as present; dropping that fallback stands in for a 4.0 Omarchy.
const as40 = "setmetatable(o, nil)\n" + media
check("on 4.0 it follows the default-opacity tag",
      rawRead(as40).indexOf("tag:negative:default-opacity\t+omaland-opaque") !== -1
      && rawRead(as40).indexOf("transparent-window") === -1)
check("a window Super + Backspace opts in is handed back before the override",
      media.indexOf('{ tag = "transparent-window" }, { tag = "-omaland-opaque" }') !== -1
      && media.indexOf('{ tag = "transparent-window" }, { tag = "-omaland-opaque" }') < media.indexOf("override"), media)
check("4.5 doesn't hand browsers back — they're opaque apps there",
      rawRead("o.transparent_window = function() end\n" + media).indexOf("chromium-based-browser") === -1)
check("each opacity slider counts", ["active", "inactive", "fullscreen"].every(function(k) {
  const o = {}; o["decoration:" + k + "_opacity"] = 0.5
  return Lua.lowersOpacity(o)
}))

const mediaRead = readSource(media)
check("media rules are detected by the harness", mediaRead.mediaTagged && mediaRead.mediaOverride)
check("media rules are not mistaken for Full opacity", mediaRead.opaque === false)
check("Full opacity is not mistaken for media rules",
      !readSource(opaque).mediaTagged && !readSource(opaque).mediaOverride)
const offRead = readBlock(Lua.applyBlock("", mediaOff))
check("off reads back as tagged without the override", offRead.mediaTagged && !offRead.mediaOverride)
check("a block from before the switch reads as the default, not off", (function() {
  const legacy = readSource("")
  return !legacy.mediaTagged && !legacy.mediaOverride
})())

const bothRules = Lua.renderWindowsBody({ "decoration:active_opacity": 0.8, "omaland:opaque_windows": true })
check("Full opacity comes before the media override",
      bothRules.indexOf('".*"') !== -1 && bothRules.indexOf('".*"') < bothRules.indexOf("override"), bothRules)
check("both rules read back", readSource(bothRules).opaque && readSource(bothRules).mediaOverride)

console.log("\nMigrating older blocks")

const legacyBody = [
  'o.window(".*", { opacity = "1 1" })',
  'o.window({ tag = "negative:default-opacity" }, { tag = "+omaland-opaque" })',
  'o.window({ tag = "chromium-based-browser" }, { tag = "-omaland-opaque" })',
  'o.window({ tag = "firefox-based-browser" }, { tag = "-omaland-opaque" })',
  'o.window({ tag = "omaland-opaque" }, { opacity = "1 override 1 override 1 override" })'
].join("\n")
const legacyFile = "-- mine\nhl.config({})\n\n" + Lua.applyBlock("", legacyBody) + "-- after\n"

const on40 = Lua.migrateWindowsBlock(legacyFile, false)
check("legacy media tagging gains the 4.5 branch", on40.text.indexOf("if o.transparent_window then") !== -1, on40.text)
check("on 4.0 Full opacity stays", on40.text.indexOf('o.window(".*", { opacity = "1 1" })') !== -1 && !on40.removedFullOpacity)
check("the override survives the migration", on40.text.indexOf('{ tag = "omaland-opaque" }, { opacity = "1 override') !== -1)
check("bytes outside the fences are untouched",
      on40.text.indexOf("-- mine\nhl.config({})\n\n") === 0 && /-- after\n$/.test(on40.text))
eq("migration is idempotent", Lua.migrateWindowsBlock(on40.text, false).text, on40.text)

const on45 = Lua.migrateWindowsBlock(legacyFile, true)
check("on 4.5 Full opacity leaves the block",
      on45.text.indexOf('o.window(".*", { opacity = "1 1" })') === -1 && on45.removedFullOpacity, on45.text)
check("and reads back as off", readBlock(on45.text).opaque === false)
check("media still reads back as on", readBlock(on45.text).mediaTagged && readBlock(on45.text).mediaOverride)
eq("a current block is left alone",
   Lua.migrateWindowsBlock(Lua.applyBlock("", Lua.renderWindowsBody(dimmed)), true).text,
   Lua.applyBlock("", Lua.renderWindowsBody(dimmed)))
eq("a file without a block is left alone", Lua.migrateWindowsBlock("-- nothing\n", true).text, "-- nothing\n")

console.log("\nAppearance presets")

const scan = Lua.parseToggles([
  "shipped\tcorners-sharp", "shipped\tno-animations", "shipped\twindow-glassy", "shipped\twindow-opaque",
  "active\tno-animations",
  "k\tdecoration:blur:enabled\tboolean\tfalse",
  "k\tanimations:enabled\tboolean\tfalse",
  "active\twindow-glassy",
  "k\tdecoration:blur:enabled\tboolean\ttrue",
  "k\tdecoration:blur:size\tnumber\t4",
  "w\torg\\.gnome\\.Nautilus\t0.75 0.75"
].join("\n"))
eq("shipped toggles are listed", scan.shipped.length, 4)
eq("active toggles are listed", scan.active, ["no-animations", "window-glassy"])
eq("the later toggle holds a shared option, as Omarchy loads them",
   scan.locks["decoration:blur:enabled"], "window-glassy")
eq("each toggle locks what it sets", scan.locks["animations:enabled"], "no-animations")
check("window rules lock nothing", scan.locks["org\\.gnome\\.Nautilus"] === undefined)

eq("workspace layout default is read as Omarchy reads it",
   Lua.workspaceLayoutDefault('o.workspace_mode({ default = "scrolling" })\n'), "scrolling")
eq("no default file, no default", Lua.workspaceLayoutDefault(""), "")
eq("known toggles name their menu item", Schema.toggleLabel("corners-sharp"), "Appearance › Windows › Window Corners › Sharp")
eq("the dock's glass names its menu item", Schema.toggleLabel("dock-glassy"), "Appearance › Dock › Dock Background")
check("unknown toggles still get a name", Schema.toggleLabel("future-thing").indexOf("future-thing") !== -1)

const glassy = OMARCHY + "/default/hypr/toggles/window-glassy.lua"
if (!fs.existsSync(glassy)) {
  console.log("  skip (no " + glassy + " on this machine)")
} else {
  // The toggle requires Omarchy's shared glass module; read.lua has to find it.
  const out = execFileSync("lua", [path.join(root, "read.lua"), glassy],
                           { encoding: "utf8", env: Object.assign({}, process.env, { OMARCHY_PATH: OMARCHY }) })
  check("a real toggle runs through read.lua, shared modules and all",
        Lua.parseHarness(out).overrides["decoration:blur:size"] !== undefined, out.split("\n")[0])
}

// Omarchy 4.6's Glassy presets call o.software_rendering_defaults(), which
// read.lua has no stub for; every shipped toggle has to read regardless.
const togglesDir = OMARCHY + "/default/hypr/toggles"
if (fs.existsSync(togglesDir)) {
  const unreadable = fs.readdirSync(togglesDir).filter(function(f) { return /\.lua$/.test(f) }).filter(function(f) {
    try {
      execFileSync("lua", [path.join(root, "read.lua"), path.join(togglesDir, f)],
                   { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: Object.assign({}, process.env, { OMARCHY_PATH: OMARCHY }) })
      return false
    } catch (e) { return true }
  })
  eq("every shipped toggle reads, whatever helpers it calls", unreadable, [])
}
check("a helper read.lua has never heard of is a no-op",
      rawRead("if o.brand_new_helper() then error('took the wrong path') end\nhl.config({ a = hl.get_config('x') == nil })")
        .indexOf("k\ta\tboolean\ttrue") !== -1)

const scanned = Lua.parseToggles([
  "shipped\twindow-glassy", "shipped\twindow-opaque",
  "active\twindow-glassy", "w\t.*\t0.75 0.75",
  "active\twindow-opaque", "w\ttag:transparent-window\t1 1",
  "active\tbar-glassy", "error\tbar-glassy\tglass.lua:7: attempt to call a nil value"
].join("\n"))
eq("a preset fading every window holds the media switch", scanned.locks["omaland:opaque_media"], "window-glassy")
check("a preset with a narrower rule doesn't", Lua.parseToggles(
  "active\twindow-opaque\nw\ttag:transparent-window\t1 1").locks["omaland:opaque_media"] === undefined)
eq("a preset that can't be read is reported", scanned.errors,
   [{ name: "bar-glassy", message: "glass.lua:7: attempt to call a nil value" }])

check("preview carries both bodies", (function() {
  const both = Lua.renderPreview({ "decoration:rounding": 12, "omaland:opaque_windows": true })
  return both.indexOf("rounding = 12") !== -1 && both.indexOf("o.window") !== -1
})())

console.log("\nManaged block round trip")

const userFile = [
  "-- my own config",
  "hl.config({ general = { resize_on_border = true } })",
  ""
].join("\n")

const configBody = Lua.renderConfigBody(overrides)
const withBlock = Lua.applyBlock(userFile, configBody)
check("user content is preserved verbatim", withBlock.indexOf(userFile.trim()) === 0)
eq("round trip is exact", readBlock(withBlock).overrides, overrides)
eq("re-rendering is idempotent",
   Lua.applyBlock(withBlock, Lua.renderConfigBody(readBlock(withBlock).overrides)), withBlock)
eq("clearing every override restores the original file", Lua.applyBlock(withBlock, ""), userFile)

// A block that was hand-edited between sessions has to survive being read back.
const handEdited = withBlock.replace("gaps_in = 8,", "gaps_in = 21, -- bumped by hand")
eq("hand edits are read back", readBlock(handEdited).overrides["general:gaps_in"], 21)

// The old regex reader silently accepted a table with a missing separator.
// Real Lua does not, which is the point of handing parsing to Lua.
check("a hand edit that breaks the table is reported, not guessed at", (function() {
  try { readBlock(withBlock.replace("gaps_in = 8,", "gaps_in = 21 -- ate the comma")); return false }
  catch (e) { return String(e.stderr || "").indexOf("expected") !== -1 }
})())

console.log("\nAnimation baseline")

if (baseline.length === 0) {
  console.log("  skip (no " + defaultsPath + " on this machine)")
} else {
  check("baseline parsed", baseline.length >= 10, baseline.length + " leaves")
  const windows = baseline.filter(function(l) { return l.leaf === "windows" })[0]
  check("a known leaf carries speed + curve", windows && windows.speed > 0 && windows.bezier !== "")

  const styled = baseline.filter(function(l) { return l.style })[0]
  check("styles survive parsing", !!styled, JSON.stringify(styled))

  const doubled = Lua.renderConfigBody({ "omaland:animation_speed": 2 })
  const back = readSource(doubled)
  eq("the multiplier is read back as written", back.animationSpeed, 2)
  const scaled = back.animations.filter(function(a) { return a.leaf === "windows" })[0]
  check("Omarchy's shipped speeds are scaled at load time",
        scaled && Math.abs(scaled.speed - windows.speed / 2) < 1e-9, JSON.stringify(scaled))
  check("no speed is written into the block — Omarchy's are read each load",
        !new RegExp("speed = " + String(windows.speed).replace(".", "\\.") + "|speed = " + String(windows.speed / 2).replace(".", "\\.")).test(doubled), doubled)
  eq("every shipped leaf comes through", back.animations.length, baseline.length)
  check("nothing but Lua is written — no omaland markers",
        doubled.indexOf("omaland:") === -1, doubled.split("\n")[0])
  eq("re-rendering is stable", Lua.renderConfigBody({ "omaland:animation_speed": 1.5 }),
     Lua.renderConfigBody({ "omaland:animation_speed": 1.5 }))
  check("disabled leaves stay disabled, with no speed", back.animations.some(function(a) {
    return a.leaf === "workspaces" && !a.enabled && a.speed === undefined
  }))
  check("styles survive the render/read round trip", (function() {
    const leaf = back.animations.filter(function(a) { return a.leaf === "windowsIn" })[0]
    return leaf && leaf.style === "popin 87%" && leaf.bezier === "easeOutQuint"
  })())
  check("an Omarchy file that can't be found leaves animations alone",
        rawRead("package.path = ''\n" + doubled).indexOf("\ta\t") === -1)

  // A block from before the global held each leaf's speed outright.
  const legacyLines = baseline.map(function(l) {
    const parts = ['leaf = "' + l.leaf + '"', "enabled = " + l.enabled]
    if (l.enabled) {
      parts.push("speed = " + Math.round(l.speed / 0.68 * 100) / 100)
      if (l.bezier) parts.push('bezier = "' + l.bezier + '"')
      if (l.style) parts.push('style = "' + l.style + '"')
    }
    return "hl.animation({ " + parts.join(", ") + " })"
  })
  const legacy = Lua.applyBlock("-- mine\n", Lua.renderConfigBody({ "decoration:rounding": 4 }) + "\n\n" + legacyLines.join("\n"))
  const legacyRead = readBlock(legacy)
  const legacySpeed = Lua.animationSpeedFrom(legacyRead.animations, baseline)
  eq("an old block's multiplier is measured off Omarchy's current set", legacySpeed, 0.68)
  check("an old block is recognised", Lua.hasLegacyAnimations(legacy))
  const migrated = Lua.migrateAnimationsBlock(legacy, legacySpeed)
  check("migration swaps the fixed speeds for the global",
        migrated.indexOf(Lua.SPEED_GLOBAL + " = 0.68") !== -1 && migrated.indexOf("hl.animation({ leaf") === -1, migrated)
  eq("migration keeps the rest of the block", readBlock(migrated).overrides, { "decoration:rounding": 4 })
  eq("migration keeps the multiplier", readBlock(migrated).animationSpeed, 0.68)
  check("migration leaves text outside the fences alone", migrated.indexOf("-- mine\n") === 0)
  check("a migrated block isn't migrated again", !Lua.hasLegacyAnimations(migrated)
        && Lua.migrateAnimationsBlock(migrated, 2) === migrated)
  eq("a block with no animations is left alone",
     Lua.migrateAnimationsBlock(Lua.applyBlock("", "hl.config({ a = 1 })"), 1), Lua.applyBlock("", "hl.config({ a = 1 })"))
  check("read.lua rejects broken Lua loudly", (function() {
    try { readSource("hl.config({ this is not lua"); return false } catch (e) { return true }
  })())
}

console.log("")
if (failures > 0) {
  console.log(failures + " failing\n")
  process.exit(1)
}
console.log("all passing\n")
