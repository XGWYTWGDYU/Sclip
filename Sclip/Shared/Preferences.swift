import AppKit
import Combine

enum ClipboardPanelPosition: String, CaseIterable, Identifiable {
    case bottom, top, left, right, mouse
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bottom: return "屏幕底部"
        case .top: return "屏幕顶部"
        case .left: return "屏幕左侧"
        case .right: return "屏幕右侧"
        case .mouse: return "跟随鼠标"
        }
    }
    var symbol: String {
        switch self {
        case .bottom: return "rectangle.bottomhalf.filled"
        case .top: return "rectangle.tophalf.filled"
        case .left: return "rectangle.lefthalf.filled"
        case .right: return "rectangle.righthalf.filled"
        case .mouse: return "cursorarrow.rays"
        }
    }
    var horizontal: Bool { self == .top || self == .bottom }
}

/// All non-secret settings. Credentials live in the macOS Keychain.
@MainActor
final class Preferences: ObservableObject {
    static let shared = Preferences()
    private let defaults: UserDefaults

    // General
    @Published var hideMenuBarIcon: Bool { didSet { defaults.set(hideMenuBarIcon, forKey: "hideMenuBarIcon") } }
    @Published private(set) var shortcuts: [String: KeyboardShortcut] { didSet { if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: "shortcuts") } } }
    @Published var isRecordingShortcut = false
    @Published var shortcutFailures: [String: String] = [:]

    // Screenshot
    @Published var saveDirectory: String { didSet { defaults.set(saveDirectory, forKey: "saveDirectory") } }
    @Published var windowShadow: Bool { didSet { defaults.set(windowShadow, forKey: "windowShadow") } }
    @Published var captureSound: Bool { didSet { defaults.set(captureSound, forKey: "captureSound") } }
    @Published var copyAfterCapture: Bool { didSet { defaults.set(copyAfterCapture, forKey: "copyAfterCapture") } }
    @Published var thumbnailAutoClose: Int { didSet { defaults.set(thumbnailAutoClose, forKey: "thumbnailAutoClose") } }
    @Published var freezeScreen: Bool { didSet { defaults.set(freezeScreen, forKey: "freezeScreen") } }

    // Recording
    @Published var recordCursor: Bool { didSet { defaults.set(recordCursor, forKey: "recordCursor") } }
    @Published var recordClicks: Bool { didSet { defaults.set(recordClicks, forKey: "recordClicks") } }
    @Published var recordSystemAudio: Bool { didSet { defaults.set(recordSystemAudio, forKey: "recordSystemAudio") } }
    @Published var recordMicrophone: Bool { didSet { defaults.set(recordMicrophone, forKey: "recordMicrophone") } }

    // Clipboard
    @Published var clipboardEnabled: Bool { didSet { defaults.set(clipboardEnabled, forKey: "clipboardEnabled") } }
    @Published var historyDays: Int { didSet { defaults.set(historyDays, forKey: "historyDays") } }
    @Published var historyLimit: Int { didSet { defaults.set(historyLimit, forKey: "historyLimit") } }
    /// Limits for Sclip's own records; 0 means no limit.
    @Published var translationLimit: Int { didSet { defaults.set(translationLimit, forKey: "translationLimit") } }
    @Published var captureLimit: Int { didSet { defaults.set(captureLimit, forKey: "captureLimit") } }
    @Published var captureSizeLimitMB: Int { didSet { defaults.set(captureSizeLimitMB, forKey: "captureSizeLimitMB") } }
    @Published var panelPosition: ClipboardPanelPosition { didSet { defaults.set(panelPosition.rawValue, forKey: "panelPosition") } }
    @Published var pasteDirectly: Bool { didSet { defaults.set(pasteDirectly, forKey: "pasteDirectly") } }
    @Published var linkCleanerEnabled: Bool { didSet { defaults.set(linkCleanerEnabled, forKey: "linkCleanerEnabled") } }
    @Published var trackingParameters: [String] { didSet { defaults.set(trackingParameters, forKey: "trackingParameters") } }

    // Shelf (中转站)
    @Published var shelfEnabled: Bool { didSet { defaults.set(shelfEnabled, forKey: "shelfEnabled") } }
    @Published var shelfRemoveAfterDrag: Bool { didSet { defaults.set(shelfRemoveAfterDrag, forKey: "shelfRemoveAfterDrag") } }
    @Published var shelfSoundEnabled: Bool { didSet { defaults.set(shelfSoundEnabled, forKey: "shelfSoundEnabled") } }

    // Translation
    @Published var primary: Language { didSet { defaults.set(primary.rawValue, forKey: "primary") } }
    @Published var secondary: Language { didSet { defaults.set(secondary.rawValue, forKey: "secondary") } }
    @Published var services: [String: ServiceConfiguration] { didSet { if let data = try? JSONEncoder().encode(services) { defaults.set(data, forKey: "services") } } }
    @Published private(set) var serviceOrder: [TranslationProvider] { didSet { defaults.set(serviceOrder.map(\.rawValue), forKey: "serviceOrder") } }
    /// Remembered between sessions; collapsed services are not queried at all.
    @Published var collapsedProviders: Set<TranslationProvider> { didSet { defaults.set(collapsedProviders.map(\.rawValue), forKey: "collapsedProviders") } }

    static let defaultTrackingParameters = ["utm_*", "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "mc_cid", "mc_eid", "igshid", "igsh", "si", "spm", "spm_id_from", "vd_source", "share_source", "share_medium", "share_plat", "share_session_id", "share_from", "share_tag", "unique_k", "from_spmid", "timestamp", "xsec_source", "_hsenc", "_hsmi", "ref_src", "ref_url", "yclid", "zanpid", "__twitter_impression"]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "windowShadow": true, "captureSound": true, "freezeScreen": true, "recordCursor": true,
            "clipboardEnabled": true, "historyDays": 30, "historyLimit": 1000, "pasteDirectly": true, "linkCleanerEnabled": true,
            "shelfEnabled": true, "shelfRemoveAfterDrag": true, "shelfSoundEnabled": true
        ])
        hideMenuBarIcon = defaults.bool(forKey: "hideMenuBarIcon")
        var stored = defaults.data(forKey: "shortcuts").flatMap { try? JSONDecoder().decode([String: KeyboardShortcut].self, from: $0) } ?? KeyboardShortcut.defaults
        // Actions added later get their default once, unless that combination is already taken.
        let version = defaults.integer(forKey: "shortcutsVersion")
        if version < 4 {
            var added: [ShortcutAction] = []
            if version < 2 { added.append(.captureArea) }
            if version < 3 { added.append(.scrollCapture) }
            if version < 4 { added.append(.circleSearch) }
            for action in added where stored[action.rawValue] == nil {
                if let value = KeyboardShortcut.defaults[action.rawValue], !stored.values.contains(where: { $0.matches(value) }) { stored[action.rawValue] = value }
            }
            defaults.set(4, forKey: "shortcutsVersion")
        }
        shortcuts = stored

        saveDirectory = defaults.string(forKey: "saveDirectory") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path
        windowShadow = defaults.bool(forKey: "windowShadow")
        captureSound = defaults.bool(forKey: "captureSound")
        copyAfterCapture = defaults.bool(forKey: "copyAfterCapture")
        thumbnailAutoClose = defaults.integer(forKey: "thumbnailAutoClose")
        freezeScreen = defaults.bool(forKey: "freezeScreen")

        recordCursor = defaults.bool(forKey: "recordCursor")
        recordClicks = defaults.bool(forKey: "recordClicks")
        recordSystemAudio = defaults.bool(forKey: "recordSystemAudio")
        recordMicrophone = defaults.bool(forKey: "recordMicrophone")

        clipboardEnabled = defaults.bool(forKey: "clipboardEnabled")
        historyDays = defaults.integer(forKey: "historyDays")
        historyLimit = defaults.integer(forKey: "historyLimit")
        translationLimit = defaults.integer(forKey: "translationLimit")
        captureLimit = defaults.integer(forKey: "captureLimit")
        captureSizeLimitMB = defaults.integer(forKey: "captureSizeLimitMB")
        panelPosition = ClipboardPanelPosition(rawValue: defaults.string(forKey: "panelPosition") ?? "") ?? .bottom
        pasteDirectly = defaults.bool(forKey: "pasteDirectly")
        linkCleanerEnabled = defaults.bool(forKey: "linkCleanerEnabled")
        trackingParameters = defaults.stringArray(forKey: "trackingParameters") ?? Self.defaultTrackingParameters

        shelfEnabled = defaults.bool(forKey: "shelfEnabled")
        shelfRemoveAfterDrag = defaults.bool(forKey: "shelfRemoveAfterDrag")
        shelfSoundEnabled = defaults.bool(forKey: "shelfSoundEnabled")

        primary = Language(rawValue: defaults.string(forKey: "primary") ?? "") ?? .zhHans
        secondary = Language(rawValue: defaults.string(forKey: "secondary") ?? "") ?? .en
        var configured = defaults.data(forKey: "services").flatMap { try? JSONDecoder().decode([String: ServiceConfiguration].self, from: $0) } ?? [:]
        for provider in TranslationProvider.allCases where configured[provider.rawValue] == nil {
            configured[provider.rawValue] = ServiceConfiguration(enabled: !provider.needsKey, endpoint: provider.defaultEndpoint, model: provider.defaultModel)
        }
        services = configured
        var order: [TranslationProvider] = []
        for raw in defaults.stringArray(forKey: "serviceOrder") ?? [] {
            if let provider = TranslationProvider(rawValue: raw), !order.contains(provider) { order.append(provider) }
        }
        serviceOrder = order + TranslationProvider.allCases.filter { !order.contains($0) }
        collapsedProviders = Set((defaults.stringArray(forKey: "collapsedProviders") ?? []).compactMap(TranslationProvider.init(rawValue:)))
    }

    var saveFolder: URL { URL(fileURLWithPath: (saveDirectory as NSString).expandingTildeInPath, isDirectory: true) }

    func configuration(_ provider: TranslationProvider) -> ServiceConfiguration {
        services[provider.rawValue] ?? .init(endpoint: provider.defaultEndpoint, model: provider.defaultModel)
    }
    var enabledProviders: [TranslationProvider] { serviceOrder.filter { configuration($0).enabled } }
    func moveEnabledServices(from offsets: IndexSet, to destination: Int) {
        let enabled = enabledProviders
        guard !offsets.isEmpty, offsets.allSatisfy(enabled.indices.contains), (0...enabled.count).contains(destination) else { return }
        let moving = offsets.sorted().map { enabled[$0] }
        var reordered = enabled.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        let insertion = destination - offsets.filter { $0 < destination }.count
        reordered.insert(contentsOf: moving, at: insertion)
        var iterator = reordered.makeIterator()
        serviceOrder = serviceOrder.map { configuration($0).enabled ? iterator.next()! : $0 }
    }

    func shortcut(_ action: ShortcutAction) -> KeyboardShortcut? { shortcuts[action.rawValue] }
    func setShortcut(_ shortcut: KeyboardShortcut?, for action: ShortcutAction) throws {
        if let shortcut, let duplicate = ShortcutAction.allCases.first(where: { $0 != action && shortcuts[$0.rawValue]?.matches(shortcut) == true }) {
            throw AppError.message("这个快捷键已用于「\(duplicate.title)」。")
        }
        shortcuts[action.rawValue] = shortcut
    }
    func restoreShortcuts(_ group: ShortcutGroup) {
        var updated = shortcuts
        for action in ShortcutAction.allCases where action.group == group { updated[action.rawValue] = KeyboardShortcut.defaults[action.rawValue] }
        shortcuts = updated
    }
}
