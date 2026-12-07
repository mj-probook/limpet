// Limpet: remembers where your windows sit for each set of displays and puts
// them back when the displays change, an app launches, or the Mac wakes.
//
// Everything goes through the public Accessibility API (AXUIElement).

import ApplicationServices
import Cocoa
import ServiceManagement

// MARK: - Logging

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Limpet.log")
    private static let lock = NSLock()
    private static let stamp = ISO8601DateFormatter()
    static var echo = false

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        if echo { print(message) }
        let line = Data("\(stamp.string(from: Date())) \(message)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }
}

// MARK: - Displays

struct DisplayInfo: Codable, Equatable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var bounds: CGRect

    var key: String {
        "\(vendor)-\(model)-\(serial)@\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width))x\(Int(bounds.height))"
    }
}

/// The active displays, in a stable order. Bounds are in the same global
/// top-left coordinate space the Accessibility API uses for window frames.
func currentDisplays() -> [DisplayInfo] {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    return ids.prefix(Int(count)).map {
        DisplayInfo(
            vendor: CGDisplayVendorNumber($0),
            model: CGDisplayModelNumber($0),
            serial: CGDisplaySerialNumber($0),
            bounds: CGDisplayBounds($0))
    }.sorted { $0.key < $1.key }
}

/// One string per arrangement: same monitors in a different arrangement is a
/// different layout, because window frames are global coordinates.
func configKey(_ displays: [DisplayInfo]) -> String {
    displays.map(\.key).joined(separator: "|")
}

func describe(_ displays: [DisplayInfo]) -> String {
    let sizes = displays.map { "\(Int($0.bounds.width)) × \(Int($0.bounds.height))" }
    return "\(displays.count) display\(displays.count == 1 ? "" : "s") (\(sizes.joined(separator: ", ")))"
}

// MARK: - Accessibility helpers

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value
}

func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    axValue(element, attribute) as? String
}

func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    (axValue(element, attribute) as? NSNumber)?.boolValue
}

func axElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
    (axValue(element, attribute) as? [AXUIElement]) ?? []
}

func axPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    guard let raw = axValue(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
}

func axSize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    guard let raw = axValue(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
}

@discardableResult
func axSetPosition(_ element: AXUIElement, _ point: CGPoint) -> Bool {
    var point = point
    guard let value = AXValueCreate(.cgPoint, &point) else { return false }
    return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
}

@discardableResult
func axSetSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
    var size = size
    guard let value = AXValueCreate(.cgSize, &size) else { return false }
    return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
}

// MARK: - Model

struct SavedWindow: Codable, Equatable {
    var title: String
    var subrole: String
    /// Roles of the window's direct children: a cheap fingerprint that tells
    /// window kinds apart when the title has changed.
    var childRoles: [String]
    var document: String?
    var frame: CGRect
}

struct SavedApp: Codable, Equatable {
    var name: String
    var windows: [SavedWindow]
}

struct Layout: Codable {
    var displays: [DisplayInfo]
    var apps: [String: SavedApp]
    var savedAt: Date

    var windowCount: Int { apps.values.reduce(0) { $0 + $1.windows.count } }
}

/// Everything Limpet keeps on disk: the named configurations, and which one
/// is in use for each display arrangement.
///
/// A configuration belongs to the display arrangement it was saved on, because
/// window frames are global coordinates. One arrangement can have several
/// configurations; exactly one of them is in use there at a time, and that is
/// the one saved into and restored from.
struct Library: Codable {
    /// Configurations by name. Names are unique across all arrangements.
    var configs: [String: Layout] = [:]
    /// Display arrangement key → name of the configuration in use there.
    var active: [String: String] = [:]

    init() {}

    /// Adopts a file written before configurations had names: one unnamed
    /// layout per display arrangement.
    init(legacy: [String: Layout]) {
        for (_, layout) in legacy.sorted(by: { $0.key < $1.key }) {
            let name = uniqueName(Library.defaultName(layout.displays))
            configs[name] = layout
            active[configKey(layout.displays)] = name
        }
    }

    /// What a configuration is called until the user renames it.
    static func defaultName(_ displays: [DisplayInfo]) -> String {
        displays.map { "\(Int($0.bounds.width)) × \(Int($0.bounds.height))" }.joined(separator: " + ")
    }

    func uniqueName(_ base: String) -> String {
        var name = base, suffix = 2
        while configs[name] != nil {
            name = "\(base) \(suffix)"
            suffix += 1
        }
        return name
    }

    /// Names of the configurations saved on this arrangement, in menu order.
    func names(for displays: [DisplayInfo]) -> [String] {
        let key = configKey(displays)
        return configs.filter { configKey($0.value.displays) == key }.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The configuration in use on this arrangement: the one last chosen, else
    /// the one saved most recently. Nil when nothing was ever saved here.
    func activeName(for displays: [DisplayInfo]) -> String? {
        let candidates = names(for: displays)
        if let chosen = active[configKey(displays)], candidates.contains(chosen) { return chosen }
        return candidates.max { configs[$0]!.savedAt < configs[$1]!.savedAt }
    }

    /// Writes captured windows into the configuration in use on this
    /// arrangement, starting one under a default name when there is none.
    /// Apps that were not captured (not running, or no open windows) keep what
    /// was saved for them before. Returns false when nothing differed, and
    /// when no display is on: there are no window positions to keep then.
    mutating func record(_ captured: [String: SavedApp], displays: [DisplayInfo]) -> Bool {
        guard !displays.isEmpty else { return false }
        let name = activeName(for: displays) ?? uniqueName(Library.defaultName(displays))
        let existing = configs[name]
        if let existing, captured.allSatisfy({ existing.apps[$0.key] == $0.value }) { return false }
        var layout = existing ?? Layout(displays: displays, apps: [:], savedAt: Date())
        layout.savedAt = Date()
        layout.apps.merge(captured) { _, new in new }
        configs[name] = layout
        active[configKey(displays)] = name
        return true
    }

    /// Adds a configuration for this arrangement and puts it in use there.
    /// Returns false when the name is empty or already taken, or no display is on.
    mutating func create(_ name: String, displays: [DisplayInfo], apps: [String: SavedApp]) -> Bool {
        guard !name.isEmpty, configs[name] == nil, !displays.isEmpty else { return false }
        configs[name] = Layout(displays: displays, apps: apps, savedAt: Date())
        active[configKey(displays)] = name
        return true
    }

    /// Puts a configuration in use on this arrangement. Returns false when it
    /// does not exist or was saved on a different arrangement.
    mutating func activate(_ name: String, displays: [DisplayInfo]) -> Bool {
        guard names(for: displays).contains(name) else { return false }
        active[configKey(displays)] = name
        return true
    }

    /// Returns false when `old` does not exist or `new` is empty or taken.
    mutating func rename(_ old: String, to new: String) -> Bool {
        guard let layout = configs[old], !new.isEmpty, configs[new] == nil else { return false }
        configs[old] = nil
        configs[new] = layout
        for (key, name) in active where name == old { active[key] = new }
        return true
    }

    /// Returns false when there is no such configuration.
    mutating func delete(_ name: String) -> Bool {
        guard configs.removeValue(forKey: name) != nil else { return false }
        active = active.filter { $0.value != name }
        return true
    }
}

struct Target {
    let pid: pid_t
    let bundleID: String
    let name: String
}

struct LiveWindow {
    let element: AXUIElement
    let info: SavedWindow
}

/// System processes that own no windows worth moving.
let neverTouch: Set<String> = [
    "com.apple.dock", "com.apple.systemuiserver", "com.apple.notificationcenterui",
    "com.apple.controlcenter", "com.apple.Spotlight", "com.apple.loginwindow",
]

/// Call on the main thread.
func runningTargets(only bundleID: String? = nil) -> [Target] {
    let own = Bundle.main.bundleIdentifier
    return NSWorkspace.shared.runningApplications.compactMap { app in
        guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
              id != own, !neverTouch.contains(id), bundleID == nil || bundleID == id
        else { return nil }
        return Target(pid: app.processIdentifier, bundleID: id, name: app.localizedName ?? id)
    }
}

/// The app's ordinary windows. Minimised and full-screen windows are skipped:
/// neither has a frame worth saving or restoring.
func liveWindows(pid: pid_t) -> [LiveWindow] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2.0)
    return axElements(app, kAXWindowsAttribute).compactMap { window in
        let subrole = axString(window, kAXSubroleAttribute) ?? ""
        guard subrole == "AXStandardWindow" || subrole == "AXDialog" else { return nil }
        if axBool(window, kAXMinimizedAttribute) == true { return nil }
        if axBool(window, "AXFullScreen") == true { return nil }
        guard let origin = axPoint(window, kAXPositionAttribute),
              let size = axSize(window, kAXSizeAttribute),
              size.width >= 50, size.height >= 50
        else { return nil }
        let roles = axElements(window, kAXChildrenAttribute).prefix(40)
            .map { axString($0, kAXRoleAttribute) ?? "?" }
        return LiveWindow(
            element: window,
            info: SavedWindow(
                title: axString(window, kAXTitleAttribute) ?? "",
                subrole: subrole,
                childRoles: Array(roles),
                document: axString(window, kAXDocumentAttribute),
                frame: CGRect(origin: origin, size: size)))
    }
}

// MARK: - Matching

func matchScore(_ saved: SavedWindow, _ live: SavedWindow) -> Int {
    var score = 0
    if saved.subrole == live.subrole { score += 20 }
    if !saved.title.isEmpty, saved.title == live.title { score += 100 }
    if let document = saved.document, !document.isEmpty, document == live.document { score += 60 }
    if saved.childRoles == live.childRoles { score += 20 }
    if saved.frame.size == live.frame.size { score += 5 }
    if saved.frame == live.frame { score += 5 }
    return score
}

/// Best pairs first; each saved and each live window is used once. A pair
/// needs at least a matching subrole, so a dialog never takes a main window's
/// frame. Returns (saved index, live index).
func matchWindows(saved: [SavedWindow], live: [SavedWindow]) -> [(Int, Int)] {
    var candidates: [(score: Int, saved: Int, live: Int)] = []
    for (s, savedWindow) in saved.enumerated() {
        for (l, liveWindow) in live.enumerated() {
            let score = matchScore(savedWindow, liveWindow)
            if score >= 20 { candidates.append((score, s, l)) }
        }
    }
    candidates.sort { ($0.score, -$0.saved, -$0.live) > ($1.score, -$1.saved, -$1.live) }
    var usedSaved = Set<Int>(), usedLive = Set<Int>(), pairs: [(Int, Int)] = []
    for candidate in candidates where !usedSaved.contains(candidate.saved) && !usedLive.contains(candidate.live) {
        usedSaved.insert(candidate.saved)
        usedLive.insert(candidate.live)
        pairs.append((candidate.saved, candidate.live))
    }
    return pairs
}

func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1
        && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
}

// MARK: - Engine

struct StoreResult {
    var apps = 0
    var windows = 0
}

struct RestoreResult {
    /// The configuration that was restored; nil when none exists for these displays.
    var config: String?
    var moved = 0
    var inPlace = 0
    var failed = 0
}

final class Engine {
    static let shared = Engine()

    /// All Accessibility work happens here so a slow app never blocks the menu.
    let queue = DispatchQueue(label: "limpet.engine")

    private let lock = NSLock()
    /// `LIMPET_DIR` points Limpet at another folder, for trying things without
    /// touching the real configurations.
    private let directory = ProcessInfo.processInfo.environment["LIMPET_DIR"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Limpet")
    private var file: URL { directory.appendingPathComponent("layouts.json") }
    private var loadedLegacy = false

    private init() {}

    /// Read from disk every time, so the menu-bar app and the command line
    /// never work from a stale copy of each other's saves.
    private func load() -> Library {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        loadedLegacy = false
        guard let data = try? Data(contentsOf: file) else { return Library() }
        if let library = try? decoder.decode(Library.self, from: data) { return library }
        guard let legacy = try? decoder.decode([String: Layout].self, from: data) else { return Library() }
        loadedLegacy = true
        return Library(legacy: legacy)
    }

    func library() -> Library {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    private func persist(_ library: Library, backup: Bool) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func keepCopy(as name: String) {
            let copy = directory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: file, to: copy)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // The first write replaces the pre-names file format; keep that file.
            if loadedLegacy { keepCopy(as: "layouts.unnamed.json") }
            if backup, FileManager.default.fileExists(atPath: file.path) { keepCopy(as: "layouts.previous.json") }
            try encoder.encode(library).write(to: file, options: .atomic)
        } catch {
            Log.write("Could not write layouts: \(error.localizedDescription)")
        }
    }

    /// The one way to change what is saved: loads the library, applies
    /// `change`, and writes the result when `change` returns true. Returns
    /// what `change` returned.
    @discardableResult
    func update(backup: Bool = false, _ change: (inout Library) -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var library = load()
        guard change(&library) else { return false }
        persist(library, backup: backup)
        return true
    }

    /// Reads the current windows of the given apps. Slow (one Accessibility
    /// round trip per app), so call it on `queue`.
    func capture(targets: [Target]) -> [String: SavedApp] {
        var captured: [String: SavedApp] = [:]
        for target in targets {
            let windows = liveWindows(pid: target.pid).map(\.info)
            guard !windows.isEmpty else { continue }
            captured[target.bundleID, default: SavedApp(name: target.name, windows: [])].windows += windows
        }
        return captured
    }

    /// A manual save into the configuration in use: capture and record in one step.
    func store(displays: [DisplayInfo], targets: [Target]) -> StoreResult {
        let captured = capture(targets: targets)
        let result = StoreResult(apps: captured.count,
                                 windows: captured.values.reduce(0) { $0 + $1.windows.count })
        update(backup: true) { $0.record(captured, displays: displays) }
        let name = library().activeName(for: displays) ?? "?"
        Log.write("Saved \(result.windows) windows in \(result.apps) apps to “\(name)” for \(describe(displays))")
        return result
    }

    func restore(displays: [DisplayInfo], targets: [Target], dryRun: Bool = false) -> RestoreResult {
        var result = RestoreResult()
        let library = library()
        guard let name = library.activeName(for: displays), let layout = library.configs[name] else {
            Log.write("No configuration saved for \(describe(displays)); nothing to restore")
            return result
        }
        result.config = name
        for target in targets {
            guard let saved = layout.apps[target.bundleID] else { continue }
            let live = liveWindows(pid: target.pid)
            for (savedIndex, liveIndex) in matchWindows(saved: saved.windows, live: live.map(\.info)) {
                let wanted = saved.windows[savedIndex].frame
                let window = live[liveIndex]
                if nearlyEqual(window.info.frame, wanted) {
                    result.inPlace += 1
                    continue
                }
                if dryRun {
                    Log.write("Would move \(target.name) “\(window.info.title.prefix(40))” \(window.info.frame) → \(wanted)")
                    result.moved += 1
                    continue
                }
                // Position, size, position: a window moved onto another display
                // can have its size clamped by the display it started on.
                let positioned = axSetPosition(window.element, wanted.origin)
                axSetSize(window.element, wanted.size)
                axSetPosition(window.element, wanted.origin)
                if positioned { result.moved += 1 } else { result.failed += 1 }
            }
        }
        Log.write("\(dryRun ? "Dry run" : "Restore") of “\(name)” for \(describe(displays)): "
            + "\(result.moved) moved, \(result.inPlace) already in place, \(result.failed) failed")
        return result
    }
}

// MARK: - Menu-bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let defaults = UserDefaults.standard

    private var settledKey = ""
    private var displaysChanged = false
    private var settle: DispatchWorkItem?
    private var lastMessage = ""

    // Auto-save writes whatever is on screen, so it must never run while the
    // windows are in a state macOS put them in: during a display change,
    // around sleep, or before a launching app's windows have been restored.
    private var autoSaveTimer: Timer?
    private var holdUntil = Date.distantPast
    private var launchHolds: [String: Date] = [:]
    private var generation = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["AutoSave": true, "RestoreOnDisplayChange": true, "RestoreOnAppLaunch": true])
        settledKey = configKey(currentDisplays())

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon("macwindow.on.rectangle")
        menu.delegate = self
        statusItem.menu = menu

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(appLaunched(_:)),
                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake),
                              name: NSWorkspace.didWakeNotification, object: nil)

        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.autoSave() }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        autoSaveTimer = timer

        // First run: have macOS show its "allow Accessibility" prompt.
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(prompt)
        Log.write("Limpet launched. Accessibility \(trusted ? "granted" : "not granted yet"). \(describe(currentDisplays()))")
    }

    private func setIcon(_ symbol: String) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Limpet")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func flash(_ message: String) {
        lastMessage = message
        setIcon("checkmark.circle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.setIcon("macwindow.on.rectangle")
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let displays = currentDisplays()

        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func action(_ title: String, _ selector: Selector, checked: Bool? = nil,
                    config: String? = nil, in menu: NSMenu = menu) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = config
            if let checked { item.state = checked ? .on : .off }
            menu.addItem(item)
        }

        let library = Engine.shared.library()
        let current = library.activeName(for: displays)
        func saved(_ layout: Layout) -> String {
            let when = RelativeDateTimeFormatter().localizedString(for: layout.savedAt, relativeTo: Date())
            return "\(layout.windowCount) windows saved \(when)"
        }

        if let current, let layout = library.configs[current] {
            info(current)
            info(describe(displays))
            info(saved(layout))
        } else {
            info(describe(displays))
            info("Nothing saved for these displays yet")
        }
        if !lastMessage.isEmpty { info(lastMessage) }
        menu.addItem(.separator())

        action("Save Window Positions", #selector(saveAll))
        action("Restore Window Positions", #selector(restoreAll))
        menu.addItem(.separator())

        // The configurations saved on the displays connected now: choose one
        // to switch to it.
        for name in library.names(for: displays) {
            action(name, #selector(chooseConfig(_:)), checked: name == current, config: name)
        }
        action("New Configuration…", #selector(newConfig))
        if let current {
            action("Rename “\(current)”…", #selector(renameConfig(_:)), config: current)
            action("Delete “\(current)”…", #selector(deleteConfig(_:)), config: current)
        }
        // Configurations saved on other displays can be renamed and deleted
        // from here, but only used once those displays are connected.
        let elsewhere = library.configs.keys.filter { !library.names(for: displays).contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if !elsewhere.isEmpty {
            let others = NSMenuItem(title: "Other Display Setups", action: nil, keyEquivalent: "")
            others.submenu = NSMenu()
            for name in elsewhere {
                let layout = library.configs[name]!
                let entry = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                entry.submenu = NSMenu()
                action("Rename…", #selector(renameConfig(_:)), config: name, in: entry.submenu!)
                action("Delete…", #selector(deleteConfig(_:)), config: name, in: entry.submenu!)
                entry.submenu!.insertItem(.separator(), at: 0)
                for (index, line) in [describe(layout.displays), saved(layout)].enumerated() {
                    let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    entry.submenu!.insertItem(item, at: index)
                }
                others.submenu!.addItem(entry)
            }
            menu.addItem(others)
        }
        menu.addItem(.separator())

        action("Save Automatically", #selector(toggleAutoSave), checked: defaults.bool(forKey: "AutoSave"))
        action("Restore When Displays Change", #selector(toggleDisplayChange),
               checked: defaults.bool(forKey: "RestoreOnDisplayChange"))
        action("Restore When Apps Launch", #selector(toggleAppLaunch),
               checked: defaults.bool(forKey: "RestoreOnAppLaunch"))
        action("Open at Login", #selector(toggleLogin), checked: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            action("Allow Accessibility Access…", #selector(openAccessibilitySettings))
            menu.addItem(.separator())
        }
        action("Quit Limpet", #selector(quit))
    }

    // MARK: Actions

    /// A failed action is a popup, never a silent no-op.
    private func alert(_ title: String, _ text: String, settingsButton: Bool = false) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: settingsButton ? "Open System Settings" : "OK")
        if settingsButton { alert.addButton(withTitle: "Cancel") }
        if alert.runModal() == .alertFirstButtonReturn, settingsButton { openAccessibilitySettings() }
    }

    private func requireAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        alert("Limpet needs Accessibility access",
              "macOS only lets an app read and move other apps' windows once you allow it under "
                  + "Privacy & Security → Accessibility.",
              settingsButton: true)
        return false
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func saveAll() {
        guard requireAccessibility() else { return }
        let displays = currentDisplays(), targets = runningTargets()
        Engine.shared.queue.async {
            let result = Engine.shared.store(displays: displays, targets: targets)
            DispatchQueue.main.async {
                if result.windows == 0 {
                    self.alert("No windows were saved", "Limpet could not read any open windows.")
                } else {
                    self.flash("Saved \(result.windows) windows in \(result.apps) apps")
                }
            }
        }
    }

    /// Asks for a configuration name. Nil when cancelled or left blank.
    private func askName(_ title: String, _ text: String, initial: String = "", button: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = "home ultrawide"
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Records the windows as they are now into the configuration in use, as
    /// the last step before leaving it. Skipped whenever auto-save would be.
    /// Call on the engine queue with what `recordable` returned on the main thread.
    private func saveOutgoing(_ targets: [Target]?, displays: [DisplayInfo]) {
        guard let targets else { return }
        let captured = Engine.shared.capture(targets: targets)
        Engine.shared.update { $0.record(captured, displays: displays) }
    }

    /// Switch to another configuration saved on these displays: the one being
    /// left keeps the windows as they are now, then the chosen one is restored.
    @objc private func chooseConfig(_ sender: NSMenuItem) {
        guard requireAccessibility(), let name = sender.representedObject as? String else { return }
        let displays = currentDisplays(), outgoing = recordable(displays), targets = runningTargets()
        hold(60)
        Engine.shared.queue.async {
            if Engine.shared.library().activeName(for: displays) != name {
                self.saveOutgoing(outgoing, displays: displays)
            }
            guard Engine.shared.update({ $0.activate(name, displays: displays) }) else { return }
            Log.write("Switched to “\(name)”")
            DispatchQueue.main.async {
                self.restore(reason: "switched to “\(name)”", targets: targets, reportMissing: true)
            }
        }
    }

    /// A new configuration starts as the windows are now and becomes the one
    /// in use on these displays.
    @objc private func newConfig() {
        guard requireAccessibility(),
              let name = askName("New configuration",
                                 "Saves where your windows are now under this name, for the displays connected now.",
                                 button: "Save")
        else { return }
        let displays = currentDisplays(), outgoing = recordable(displays), targets = runningTargets()
        hold(5)
        Engine.shared.queue.async {
            self.saveOutgoing(outgoing, displays: displays)
            let captured = Engine.shared.capture(targets: targets)
            let created = Engine.shared.update(backup: true) { $0.create(name, displays: displays, apps: captured) }
            DispatchQueue.main.async {
                if created {
                    Log.write("Created “\(name)” for \(describe(displays))")
                    self.flash("Created “\(name)”")
                } else if displays.isEmpty {
                    self.alert("No display is on", "Limpet saves window positions for the displays that are on.")
                } else {
                    self.alert("“\(name)” already exists", "Choose a name no other configuration has.")
                }
            }
        }
    }

    @objc private func renameConfig(_ sender: NSMenuItem) {
        guard let old = sender.representedObject as? String,
              let new = askName("Rename “\(old)”", "", initial: old, button: "Rename"), new != old
        else { return }
        if Engine.shared.update({ $0.rename(old, to: new) }) {
            Log.write("Renamed “\(old)” to “\(new)”")
        } else {
            alert("“\(new)” already exists", "Choose a name no other configuration has.")
        }
    }

    @objc private func deleteConfig(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.messageText = "Delete “\(name)”?"
        confirm.informativeText = "Its saved window positions are removed."
        confirm.addButton(withTitle: "Delete")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        // Keep auto-save from re-creating it out of a capture already under way.
        hold(1)
        if Engine.shared.update(backup: true, { $0.delete(name) }) { Log.write("Deleted “\(name)”") }
    }

    @objc private func restoreAll() {
        guard requireAccessibility() else { return }
        restore(reason: "menu", targets: runningTargets(), reportMissing: true)
    }

    private func restore(reason: String, targets: [Target], reportMissing: Bool = false) {
        let displays = currentDisplays()
        hold(60)
        Engine.shared.queue.async {
            Log.write("Restore requested (\(reason))")
            let result = Engine.shared.restore(displays: displays, targets: targets)
            DispatchQueue.main.async {
                // Unless the Mac started going to sleep meanwhile, let auto-save
                // resume once the moved windows have had a moment to settle.
                if self.holdUntil != .distantFuture { self.holdUntil = Date().addingTimeInterval(5) }
                if result.config == nil {
                    if reportMissing {
                        self.alert("Nothing saved for these displays",
                                   "Arrange your windows, then choose Save Window Positions.")
                    }
                } else if result.failed > 0, reportMissing {
                    self.alert("Some windows could not be moved",
                               "\(result.failed) window\(result.failed == 1 ? "" : "s") refused to move.")
                } else if result.moved > 0 {
                    self.flash("Moved \(result.moved) window\(result.moved == 1 ? "" : "s") back to “\(result.config ?? "")”")
                } else if reportMissing {
                    self.flash("Everything is already in place")
                }
            }
        }
    }

    @objc private func toggleAutoSave() {
        defaults.set(!defaults.bool(forKey: "AutoSave"), forKey: "AutoSave")
    }

    @objc private func toggleDisplayChange() {
        defaults.set(!defaults.bool(forKey: "RestoreOnDisplayChange"), forKey: "RestoreOnDisplayChange")
    }

    @objc private func toggleAppLaunch() {
        defaults.set(!defaults.bool(forKey: "RestoreOnAppLaunch"), forKey: "RestoreOnAppLaunch")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            alert("Could not change Open at Login", error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Auto-save

    private func hold(_ seconds: TimeInterval) {
        generation += 1
        holdUntil = max(holdUntil, Date().addingTimeInterval(seconds))
    }

    /// Every ten seconds, record where the windows are for the current display
    /// set. The last save before a display change is the layout that gets
    /// restored afterwards, so nothing here may run mid-change.
    private func autoSave() {
        let displays = currentDisplays()
        guard let targets = recordable(displays) else { return }
        let started = generation
        Engine.shared.queue.async {
            let captured = Engine.shared.capture(targets: targets)
            DispatchQueue.main.async {
                // Throw the capture away if anything happened while it was being
                // read: the windows in it may already have been moved by macOS.
                guard self.generation == started, Date() >= self.holdUntil,
                      configKey(currentDisplays()) == self.settledKey
                else { return }
                let held = self.launchHolds
                let safe = captured.filter { held[$0.key] == nil }
                Engine.shared.queue.async {
                    Engine.shared.update { $0.record(safe, displays: displays) }
                }
            }
        }
    }

    /// The apps whose windows may be recorded right now, or nil when nothing
    /// may be: auto-save is off, or the windows are where macOS put them.
    private func recordable(_ displays: [DisplayInfo]) -> [Target]? {
        guard defaults.bool(forKey: "AutoSave"), AXIsProcessTrusted(), Date() >= holdUntil,
              configKey(displays) == settledKey
        else { return nil }
        let now = Date()
        launchHolds = launchHolds.filter { $0.value > now }
        return runningTargets().filter { launchHolds[$0.bundleID] == nil }
    }

    // MARK: Triggers

    /// Fires for dock and menu-bar changes too, and several times while
    /// displays reconnect. Only act once the display set has really changed,
    /// and only after it has been quiet for two seconds.
    @objc private func screensChanged() {
        if configKey(currentDisplays()) != settledKey { displaysChanged = true }
        hold(displaysChanged ? 15 : 4)
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.displaysSettled() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func displaysSettled() {
        let key = configKey(currentDisplays())
        let changed = displaysChanged || key != settledKey
        displaysChanged = false
        settledKey = key
        guard changed else { return }
        // Give apps a moment to finish reacting before anything is saved, even
        // when there is no layout to restore for this display set.
        hold(8)
        guard defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
        restore(reason: "displays changed", targets: runningTargets())
    }

    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier
        else { return }
        // Keep auto-save away from this app until its windows have been
        // restored; otherwise its launch positions would replace the saved ones.
        launchHolds[bundleID] = Date().addingTimeInterval(10)
        generation += 1
        guard defaults.bool(forKey: "RestoreOnAppLaunch"), AXIsProcessTrusted() else { return }
        // Give the app time to open its windows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            let targets = runningTargets(only: bundleID)
            guard !targets.isEmpty else { return }
            self?.restore(reason: "\(bundleID) launched", targets: targets)
        }
    }

    @objc private func willSleep() {
        // Nothing is saved from here until the wake-up restore has run.
        generation += 1
        holdUntil = .distantFuture
    }

    /// Displays often reconnect one at a time on wake and macOS shuffles
    /// windows as they do. The saved layout is the state just before sleep, so
    /// restoring it is always right, and a no-op when nothing moved.
    @objc private func didWake() {
        generation += 1
        holdUntil = Date().addingTimeInterval(20)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.settledKey = configKey(currentDisplays())
            self.displaysChanged = false
            guard self.defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
            self.restore(reason: "woke from sleep", targets: runningTargets())
        }
    }
}

// MARK: - Entry point

/// Runs once and exits, for scripts and for checking things from a terminal:
///
///     Limpet --status
///     Limpet --configs
///     Limpet --store   [--config <name>] [--only <bundle id>]
///     Limpet --restore [--config <name>] [--only <bundle id>] [--dry-run]
///     Limpet --rename <old name> <new name>
///     Limpet --delete <name>
///
/// `--config` switches these displays to that configuration first; with
/// `--store` it is created when it does not exist yet. No arguments starts the
/// menu-bar app.
func runCommandLine(_ arguments: [String]) -> Never {
    Log.echo = true
    func values(after flag: String, count: Int = 1) -> [String]? {
        guard let index = arguments.firstIndex(of: flag), index + count < arguments.count else { return nil }
        return Array(arguments[(index + 1)...(index + count)])
    }
    func fail(_ message: String) -> Never {
        print(message)
        exit(1)
    }
    let engine = Engine.shared
    let displays = currentDisplays()
    let trusted = AXIsProcessTrusted()

    if arguments.contains("--rename") {
        guard let names = values(after: "--rename", count: 2) else { fail("Usage: --rename <old name> <new name>") }
        guard engine.update({ $0.rename(names[0], to: names[1]) }) else {
            fail("Could not rename: “\(names[0])” does not exist, or “\(names[1])” already does.")
        }
        Log.write("Renamed “\(names[0])” to “\(names[1])”")
    }
    if arguments.contains("--delete") {
        guard let name = values(after: "--delete")?[0] else { fail("Usage: --delete <name>") }
        guard engine.update(backup: true, { $0.delete(name) }) else { fail("No configuration named “\(name)”.") }
        Log.write("Deleted “\(name)”")
    }
    let saving = arguments.contains("--store"), restoring = arguments.contains("--restore")
    if arguments.contains("--config") {
        guard saving || restoring, let name = values(after: "--config")?[0] else {
            fail("Usage: --store|--restore --config <name>")
        }
        let switched = engine.update { $0.activate(name, displays: displays) }
            || (saving && engine.update { $0.create(name, displays: displays, apps: [:]) })
        guard switched else { fail("“\(name)” is not a configuration for these displays.") }
    }

    print("Accessibility: \(trusted ? "granted" : "NOT granted")")
    print("Displays: \(describe(displays))")
    let library = engine.library()
    if let name = library.activeName(for: displays), let layout = library.configs[name] {
        print("Configuration: “\(name)”, \(layout.windowCount) windows in \(layout.apps.count) apps, saved \(layout.savedAt)")
    } else {
        print("Configuration: none for these displays")
    }
    if arguments.contains("--configs") {
        let here = library.names(for: displays), current = library.activeName(for: displays)
        for name in library.configs.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let layout = library.configs[name]!
            let mark = name == current ? "in use" : here.contains(name) ? "these displays" : "other displays"
            print("  “\(name)”: \(mark), \(describe(layout.displays)), \(layout.windowCount) windows, saved \(layout.savedAt)")
        }
    }
    if saving || restoring {
        guard trusted else { fail("Cannot read or move windows without Accessibility access.") }
        let targets = runningTargets(only: values(after: "--only")?[0])
        if targets.isEmpty { print("No matching running apps.") }
        if saving { _ = engine.store(displays: displays, targets: targets) }
        if restoring {
            _ = engine.restore(displays: displays, targets: targets, dryRun: arguments.contains("--dry-run"))
        }
    }
    exit(0)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let commands = ["--status", "--configs", "--store", "--restore", "--rename", "--delete"]
if arguments.contains(where: commands.contains) {
    runCommandLine(arguments)
}

if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    exit(0) // already running
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
