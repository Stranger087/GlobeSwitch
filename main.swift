// GlobeSwitch — instant input-source switching on a Globe (🌐 / fn) key press.
//
// Why: macOS routes Globe-key switching through TextInputSwitcher.app, whose
// launchd job has EnablePressuredExit=1. launchd kills it when idle/under memory
// pressure and the next Globe press has to wait for a cold relaunch — that's
// the random lag "after not switching for a while". This helper stays resident
// and calls TISSelectInputSource directly, bypassing TextInputSwitcher.
//
// Globe key position is auto-detected from System Settings → Keyboard →
// Modifier Keys for every connected keyboard:
//   * default — the physical Globe key sends fn. Switches on fn DOWN, so a
//     letter typed before Globe is released (rollover) lands in the new layout;
//     reverts if the press turns out to be an fn shortcut: fn+arrows/Home/End/
//     PgUp/PgDn/Delete/F-keys (immediately), fn+letter pressed AND released
//     inside a longer hold, or fn+click;
//   * remapped — the physical Globe key sends another modifier (e.g. Globe and
//     Control swapped). A lone tap of that key switches on release; any other
//     key or click in between makes it a shortcut (Ctrl+C) and nothing happens.
//     fn keeps working wherever it was moved to.
//
// macOS may still switch on its own Globe handling (e.g. "Press 🌐 key to" is
// not "Do Nothing", or the Globe key is remapped). That would undo our switch,
// so a switch back to the original source within 3 s is re-applied.
//
// Contact bounce is ignored (re-press within 30 ms of release, or a < 30 ms blip).
//
// Requires Input Monitoring permission for GlobeSwitch.app. Recommended:
// System Settings → Keyboard → "Press 🌐 key to: Do Nothing".

import AppKit
import Carbon
import CoreGraphics
import Foundation
import IOKit

// Fresh-process permission probe (TCC answers can be cached per process).
if CommandLine.arguments.contains("--check-access") {
    exit(CGPreflightListenEventAccess() ? 0 : 1)
}

let debug = CommandLine.arguments.contains("--debug")
let bounceNs: UInt64 = 30_000_000               // bounce window / minimal human tap
let shortcutHoldNs: UInt64 = 200_000_000        // fn+letter inside a shorter hold = fast typing, not a shortcut
let maxAliasTapNs: UInt64 = 1_000_000_000       // remapped Globe held longer = modifier hold, not a tap
let echoGuardNs: UInt64 = 3_000_000_000         // window for undoing macOS's own switch-back
let fnKeycodes: Set<Int64> = [63, 179]          // kVK_Function, Globe
let otherModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
// Keys whose fn-combo is a different key (Home/End/PgUp/PgDn/ForwardDelete/F-keys): never typing.
let fnComboKeys: Set<Int64> = [123, 124, 125, 126, 115, 119, 116, 121, 117, 51,
                               122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
                               105, 107, 113, 106, 64, 79, 80, 90]
let modifierMasks: [Int64: CGEventFlags] = [
    54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
    58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl, 57: .maskAlphaShift,
]
// Device-dependent flag bits (NX_DEVICE*KEYMASK): tell left and right modifiers apart.
let deviceModifierBits: [Int64: UInt64] = [
    59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000,
]
let keyNames: [Int64: String] = [
    59: "left Control", 62: "right Control", 56: "left Shift", 60: "right Shift",
    58: "left Option", 61: "right Option", 55: "left Command", 54: "right Command",
]

// Per-press state: fn (default Globe position)
var fnDown = false
var bouncePress = false        // this press is contact bounce: ignore entirely
var pressActive = false        // this press switched the layout and may still be reverted
var previousSource: TISInputSource?
var chordKeys: Set<Int64> = [] // keys/modifiers pressed during this hold and still held
var hadChord = false
var hadClick = false
var fnDownAt: UInt64 = 0       // hardware timestamps, ns
var lastFnUpAt: UInt64 = 0

// Per-press state: remapped Globe key (lone-tap trigger)
var globeAliasKeys: Set<Int64> = []   // keycodes the physical Globe key sends after remapping
var globeLayoutKnown = false
var aliasKey: Int64?
var aliasTainted = false
var aliasDownAt: UInt64 = 0
var aliasOrigin: TISInputSource?

// Echo guard: undo macOS switching back right after our switch
var guardOriginID: String?
var guardTarget: TISInputSource?
var guardUntil: UInt64 = 0

var eventTap: CFMachPort?
var sources: [TISInputSource] = []
var lastSelectedID: String?    // what we selected last
var lastSelectedAt: UInt64 = 0

// MARK: - Logging

let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/GlobeSwitch.log")
let logHandle: FileHandle? = {
    let fm = FileManager.default
    if let size = try? fm.attributesOfItem(atPath: logURL.path)[.size] as? Int, size > 1_000_000 {
        try? fm.removeItem(at: logURL)
    }
    if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
    let h = try? FileHandle(forWritingTo: logURL)
    h?.seekToEndOfFile()
    return h
}()
let stamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()

func log(_ message: String) {
    logHandle?.write("\(stamp.string(from: Date())) \(message)\n".data(using: .utf8)!)
}

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

// MARK: - Hardware event timestamps

// CGEvent.timestamp is documented as ns but has been mach ticks on some systems.
// Detect the unit once by comparing against both clocks.
var timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
var timestampsAreTicks: Bool?

func eventNs(_ event: CGEvent) -> UInt64 {
    let ts = event.timestamp
    if timestampsAreTicks == nil {
        let ticks = mach_absolute_time()
        let ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let dTicks = ts > ticks ? ts - ticks : ticks - ts
        let dNs = ts > ns ? ts - ns : ns - ts
        timestampsAreTicks = dTicks < dNs
        log("event timestamps are \(timestampsAreTicks! ? "mach ticks" : "nanoseconds")")
    }
    return timestampsAreTicks! ? ts * UInt64(timebase.numer) / UInt64(timebase.denom) : ts
}

func ms(_ ns: UInt64) -> UInt64 { ns / 1_000_000 }
/// Saturating a - b (UInt64 subtraction traps on underflow).
func since(_ a: UInt64, _ b: UInt64) -> UInt64 { a > b ? a - b : 0 }

// MARK: - Globe key position auto-detection

// HID usages of the physical Globe/fn key: Apple vendor top case (0xFF/0x03)
// and Apple vendor keyboard (0xFF01/0x03).
let globeUsages: Set<Int64> = [0xFF_0000_0003, 0xFF01_0000_0003]
// Modifier Keys remap targets (keyboard page 0x07) → virtual keycodes.
let hidUsageToKeycode: [Int64: Int64] = [
    0x7_0000_00E0: 59, 0x7_0000_00E1: 56, 0x7_0000_00E2: 58, 0x7_0000_00E3: 55,
    0x7_0000_00E4: 62, 0x7_0000_00E5: 60, 0x7_0000_00E6: 61, 0x7_0000_00E7: 54,
]

func registryInt(_ service: io_object_t, _ key: String) -> Int {
    (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber)?.intValue ?? 0
}

/// "vendor-product" of every connected keyboard (the built-in one is "0-0").
func connectedKeyboardIDs() -> Set<String> {
    var ids: Set<String> = []
    let matching = IOServiceMatching("IOHIDDevice") as NSMutableDictionary
    matching["PrimaryUsagePage"] = 1   // Generic Desktop
    matching["PrimaryUsage"] = 6       // Keyboard
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching as CFDictionary, &iterator) == KERN_SUCCESS
    else { return ids }
    defer { IOObjectRelease(iterator) }
    var service = IOIteratorNext(iterator)
    while service != 0 {
        ids.insert("\(registryInt(service, "VendorID"))-\(registryInt(service, "ProductID"))")
        IOObjectRelease(service)
        service = IOIteratorNext(iterator)
    }
    return ids
}

/// Keycodes the physical Globe key sends on connected keyboards, from the
/// per-keyboard Modifier Keys remapping (ByHost com.apple.keyboard.modifiermapping.<vendor>-<product>-0).
/// Empty = default layout (Globe sends fn).
func globeRemapTargets() -> Set<Int64> {
    let app = kCFPreferencesAnyApplication, user = kCFPreferencesCurrentUser, host = kCFPreferencesCurrentHost
    CFPreferencesSynchronize(app, user, host)
    let prefix = "com.apple.keyboard.modifiermapping."
    guard let keys = CFPreferencesCopyKeyList(app, user, host) as? [String] else { return [] }
    let keyboards = connectedKeyboardIDs()
    var targets: Set<Int64> = []
    for key in keys where key.hasPrefix(prefix) {
        let device = key.dropFirst(prefix.count).split(separator: "-").prefix(2).joined(separator: "-")
        guard keyboards.contains(device),
              let entries = CFPreferencesCopyValue(key as CFString, app, user, host) as? [[String: Any]]
        else { continue }
        for entry in entries {
            guard let src = (entry["HIDKeyboardModifierMappingSrc"] as? NSNumber)?.int64Value,
                  globeUsages.contains(src),
                  let dst = (entry["HIDKeyboardModifierMappingDst"] as? NSNumber)?.int64Value,
                  let keycode = hidUsageToKeycode[dst]
            else { continue }
            targets.insert(keycode)
        }
    }
    return targets
}

func detectGlobeLayout() {
    let targets = globeRemapTargets()
    guard !globeLayoutKnown || targets != globeAliasKeys else { return }
    globeLayoutKnown = true
    globeAliasKeys = targets
    aliasKey = nil
    if targets.isEmpty {
        log("Globe key layout: default (Globe sends fn)")
    } else {
        let names = targets.sorted().map { keyNames[$0] ?? "keycode \($0)" }.joined(separator: " / ")
        log("Globe key layout: remapped — physical Globe sends \(names); a lone tap of it switches, fn still switches too")
    }
}

func checkGlobeSetting() {
    let usage = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int
    if usage != 0 {
        log("tip: set System Settings → Keyboard → \"Press 🌐 key to\" → \"Do Nothing\"; "
            + "otherwise macOS switches too (GlobeSwitch re-applies its choice, but you may see a flicker)")
    }
}

// MARK: - Input sources

func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
    guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
}

func sourceID(_ source: TISInputSource) -> String {
    (property(source, kTISPropertyInputSourceID) as? String) ?? "?"
}

func currentSource() -> TISInputSource { TISCopyCurrentKeyboardInputSource().takeRetainedValue() }

/// Enabled, selectable keyboard layouts / input modes, in System Settings order.
/// Excludes dictation, emoji palette, press-and-hold and other non-typing sources.
func reloadSources() {
    let filter = [
        kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        kTISPropertyInputSourceIsSelectCapable as String: true,
    ] as CFDictionary
    let all = (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]) ?? []
    let typing: Set<String> = [kTISTypeKeyboardLayout as String, kTISTypeKeyboardInputMode as String]
    sources = all.filter { typing.contains((property($0, kTISPropertyInputSourceType) as? String) ?? "") }
    log("sources: " + sources.map(sourceID).joined(separator: ", "))
}

func select(_ source: TISInputSource, reason: String) {
    let t0 = now()
    let from = sourceID(currentSource())
    lastSelectedID = sourceID(source)
    lastSelectedAt = now()
    let status = TISSelectInputSource(source)
    let took = Double(now() - t0) / 1e6
    if debug || status != noErr || took > 30 {
        log(String(format: "%@: %@ → %@ in %.1f ms (status %d)", reason, from, sourceID(source), took, status))
    }
}

/// Selects the source after `origin` and arms the echo guard.
func switchFrom(_ origin: TISInputSource, reason: String) {
    guard sources.count > 1 else { return }
    let index = sources.firstIndex { sourceID($0) == sourceID(origin) } ?? -1
    let target = sources[(index + 1) % sources.count]
    previousSource = origin
    select(target, reason: reason)
    guardOriginID = sourceID(origin)
    guardTarget = target
    guardUntil = now() + echoGuardNs
}

func revert(_ reason: String) {
    guard pressActive, let previous = previousSource else { return }
    pressActive = false
    guardTarget = nil
    select(previous, reason: "revert (\(reason))")
}

/// Undoes macOS switching back right after our switch; logs any other change we did not make.
func onSelectedSourceChanged() {
    let id = sourceID(currentSource())
    let sinceMs = ms(since(now(), lastSelectedAt))
    guard id != lastSelectedID else {
        if debug { log("confirmed \(id) after \(sinceMs) ms") }
        return
    }
    if let target = guardTarget, now() < guardUntil, id == guardOriginID {
        guardTarget = nil
        log("macOS switched back to \(id) \(sinceMs) ms after our switch — re-applying \(sourceID(target))")
        select(target, reason: "re-apply")
        return
    }
    let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
    log("EXTERNAL change → \(id), \(sinceMs) ms after our switch to \(lastSelectedID ?? "-"), frontmost=\(app)")
    lastSelectedID = id
}

// MARK: - Event tap

func handleFn(down: Bool, flags: CGEventFlags, t: UInt64) {
    if down {
        guard !fnDown else { return }
        fnDown = true
        if lastFnUpAt != 0 && since(t, lastFnUpAt) < bounceNs {
            bouncePress = true
            log("ignored fn bounce \(ms(since(t, lastFnUpAt))) ms after release")
            return
        }
        bouncePress = false
        fnDownAt = t
        chordKeys = []
        hadChord = false
        hadClick = false
        pressActive = false
        if !flags.intersection(otherModifiers).isEmpty {
            if debug { log("fn down with modifier held — shortcut, no switch") }
            return
        }
        switchFrom(currentSource(), reason: "switch")
        pressActive = true
    } else {
        guard fnDown else { return }
        fnDown = false
        lastFnUpAt = t
        if bouncePress { bouncePress = false; return }
        let held = since(t, fnDownAt)
        if debug { log("fn up after \(ms(held)) ms, chord=\(hadChord) stillHeld=\(chordKeys.count) click=\(hadClick)") }
        if held < bounceNs {
            revert("\(ms(held)) ms blip")
        } else if hadClick {
            revert("fn+click")
        } else if hadChord && chordKeys.isEmpty && held >= shortcutHoldNs {
            revert("fn+key shortcut")
        }
        // otherwise: lone tap or typing rollover — keep the new layout
        pressActive = false
    }
}

/// Remapped Globe key (e.g. Globe↔Control swap): a lone tap switches on release.
func handleAlias(key: Int64, down: Bool, flags: CGEventFlags, t: UInt64) {
    if down {
        guard aliasKey == nil else { aliasTainted = true; return }
        aliasKey = key
        aliasDownAt = t
        aliasOrigin = currentSource()
        let own = modifierMasks[key] ?? []
        aliasTainted = fnDown || !flags.intersection(otherModifiers.subtracting(own)).isEmpty
    } else {
        guard aliasKey == key else { return }
        aliasKey = nil
        let held = since(t, aliasDownAt)
        if debug { log("remapped Globe (\(keyNames[key] ?? "\(key)")) up after \(ms(held)) ms, tainted=\(aliasTainted)") }
        guard !aliasTainted, held >= bounceNs, held < maxAliasTapNs, let origin = aliasOrigin else { return }
        switchFrom(origin, reason: "switch (remapped Globe)")
    }
}

let callback: CGEventTapCallBack = { _, type, event, _ in
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        log("tap re-enabled")

    case .flagsChanged:
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let t = eventNs(event)
        if debug {
            let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
            log("flagsChanged key=\(key) flags=0x\(String(flags.rawValue, radix: 16)) pid=\(pid) lag=\((Int64(now()) - Int64(t)) / 1_000_000)ms")
        }
        if fnKeycodes.contains(key) {
            if aliasKey != nil { aliasTainted = true }
            handleFn(down: flags.contains(.maskSecondaryFn), flags: flags, t: t)
            break
        }
        if globeAliasKeys.contains(key), let bit = deviceModifierBits[key] {
            handleAlias(key: key, down: flags.rawValue & bit != 0, flags: flags, t: t)
        } else if aliasKey != nil {
            aliasTainted = true   // other modifier during remapped Globe hold
        }
        if fnDown && !bouncePress, let mask = modifierMasks[key] {
            if flags.contains(mask) { chordKeys.insert(key); hadChord = true } else { chordKeys.remove(key) }
        }

    case .keyDown:
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if fnKeycodes.contains(key) { break }
        if aliasKey != nil { aliasTainted = true }   // e.g. Ctrl+C with Globe swapped to Control
        guard fnDown, !bouncePress else { break }
        if fnComboKeys.contains(key) {
            revert("fn+navigation/F-key")
        } else {
            chordKeys.insert(key)
            hadChord = true
            if debug { log("key down during fn (+\(ms(since(eventNs(event), fnDownAt))) ms)") }
        }

    case .keyUp:
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if fnDown { chordKeys.remove(key) }

    default:   // mouse down
        if fnDown && !bouncePress { hadClick = true }
        if aliasKey != nil { aliasTainted = true }
    }
    return Unmanaged.passUnretained(event)
}

func installTap() -> Bool {
    let types: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
    let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                      options: .listenOnly, eventsOfInterest: mask,
                                      callback: callback, userInfo: nil) else { return false }
    eventTap = tap
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("event tap installed")
    return true
}

/// Asks a fresh copy of ourselves whether access is granted now.
func accessGrantedInFreshProcess() -> Bool {
    guard let exe = Bundle.main.executablePath else { return false }
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: exe)
    probe.arguments = ["--check-access"]
    do { try probe.run() } catch { return false }
    probe.waitUntilExit()
    return probe.terminationStatus == 0
}

// MARK: - Main

log("GlobeSwitch started (pid \(getpid()), debug=\(debug))")
reloadSources()
detectGlobeLayout()
checkGlobeSetting()
lastSelectedID = sourceID(currentSource())
let tisCenter = DistributedNotificationCenter.default()
tisCenter.addObserver(forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                      object: nil, queue: .main) { _ in reloadSources() }
tisCenter.addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                      object: nil, queue: .main) { _ in onSelectedSourceChanged() }
// Keyboards come and go, Modifier Keys settings change: re-detect the Globe position.
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in detectGlobeLayout() }

// A tap created before Input Monitoring is granted is silently dead, so only
// create it once access is confirmed; when it gets granted later, re-exec.
if CGPreflightListenEventAccess() && installTap() {
    // ready
} else {
    log("Input Monitoring not granted yet — requesting, will restart once granted")
    CGRequestListenEventAccess()
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        guard accessGrantedInFreshProcess(), let exe = Bundle.main.executablePath else { return }
        log("access granted — restarting")
        execv(exe, CommandLine.unsafeArgv)
    }
}
RunLoop.main.run()
