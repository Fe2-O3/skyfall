import AppKit
import SkyfallL10n
import SkyfallSession

/// Wires dictation to the app: its keys, the session, the bar and the menu.
@MainActor
final class DictationHost: NSObject, NSMenuDelegate {
    static let tapsKey = "skyfall.dictationTaps"
    static let soundsKey = "skyfall.dictationSounds"

    let controller = DictationController()
    let menu = NSMenu()
    private let l10n: L10n
    private let session: () -> RealSession?
    private let apply: (SessionEvent) -> Void
    private let button: () -> NSStatusBarButton?
    private var watcher = DictationKeyWatcher(.off)
    private var hotKey: GlobalHotKey?
    private var pasteHotKey: GlobalHotKey?
    private var recent = RecentDictations()
    /// The app in front when the person was done: the words are for that one.
    private var app: NSRunningApplication?
    private var usualImage: NSImage?

    init(
        l10n: L10n, session: @escaping () -> RealSession?, apply: @escaping (SessionEvent) -> Void,
        button: @escaping () -> NSStatusBarButton?
    ) {
        self.l10n = l10n
        self.session = session
        self.apply = apply
        self.button = button
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        controller.allowsTap = { UserDefaults.standard.bool(forKey: Self.tapsKey) }
        controller.begin = { way, words in
            guard let session = session() else { throw DictationError.busy }
            try session.beginDictation(in: NSWorkspace.shared.frontmostApplication, way: way, after: words)
        }
        controller.cancel = { session()?.cancelDictation() }
        controller.end = { [weak self] in
            self?.app = NSWorkspace.shared.frontmostApplication
            let text = try await session()?.endDictation() ?? ""
            await Self.untilModifiersAreUp()
            return text
        }
        controller.type = { [weak self] in try self?.type($0) }
        controller.onProblem = { apply(.statusText($0)) }
        controller.onPhase = { [weak self] in self?.show($0) }
        updateKeys()
    }

    // MARK: Keys

    /// The keys from Settings. None while one is recorded there: it must not
    /// start a dictation instead.
    func updateKeys(recording: Bool = false) {
        let key = recording ? .off : DictationKey.saved()
        if key != watcher.key {
            controller.giveUp()
            watcher = DictationKeyWatcher(key)
        }
        // The old ones go first, or the new ones may be refused.
        (hotKey, pasteHotKey) = (nil, nil)
        guard !recording else { return }
        hotKey = key.hotKey(l10n: l10n, released: { [weak self] in self?.controller.note(.released) }) { [weak self] in
            self?.controller.note(.pressed)
        }
        pasteHotKey = DictationKey.saved(DictationKey.pasteDefaultsKey).hotKey(l10n: l10n) { [weak self] in self?.typeLast() }
    }

    func handle(_ event: NSEvent) {
        guard event.type != .keyUp,
            let edge = watcher.note(isKeyDown: event.type == .keyDown, keyCode: event.keyCode, flags: event.modifierFlags)
        else { return }
        controller.note(edge)
    }

    /// With ⌃⌥ still down the text would be a row of shortcuts.
    private static func untilModifiersAreUp() async {
        for _ in 0..<50 where !NSEvent.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Words

    func handle(_ event: SessionEvent) {
        switch event {
        case .dictate(let words): controller.start(.voice, after: words)
        case .dictationPaused: controller.finish()
        default: break
        }
    }

    private func type(_ text: String) throws {
        guard let session = session(), let app else { return }
        if !session.saysPassword(text) { recent.add(text) }
        guard app == NSWorkspace.shared.frontmostApplication else {
            // Typed now, the words would land somewhere else.
            Self.copy(text)
            return apply(.statusText("\(DictationError.otherApp)"))
        }
        try session.typeDictated(text, into: app)
        if let notice = session.dictationNotice(controller.way) { apply(.statusText(notice)) }
    }

    @objc private func typeLast() {
        guard let text = recent.last else { return apply(.statusText("\(DictationError.nothingYet)")) }
        Task {
            await Self.untilModifiersAreUp()
            guard let app = NSWorkspace.shared.frontmostApplication else { return }
            do { try session()?.typeDictated(text, into: app) } catch { apply(.statusText("\(error)")) }
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Bar and menu

    /// Only without a key held down: the hand does not tell then when it begins and ends.
    private func play(_ sound: String) {
        guard controller.way != .hold, UserDefaults.standard.object(forKey: Self.soundsKey) as? Bool ?? true else { return }
        NSSound(named: sound)?.play()
    }

    private func show(_ phase: DictationController.Phase) {
        switch phase {
        case .recording: play("Tink")
        case .writing: play("Pop")
        case .idle: break
        }
        if phase == .idle {
            if let usualImage { button()?.image = usualImage }
            usualImage = nil
        } else {
            if usualImage == nil { usualImage = button()?.image }
            button()?.image = NSImage(
                systemSymbolName: phase == .recording ? "mic.fill" : "ellipsis.circle",
                accessibilityDescription: l10n.string("appName", table: .common)
            )
        }
        apply(.holdingToTalk(phase == .recording))
        // While they are tidied the words stay on the bar.
        if phase != .writing { apply(.dictating(phase == .recording ? controller.way : nil)) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            return item
        }
        let isRecording = controller.phase == .recording
        _ = add(
            l10n.string(isRecording ? "dictation.menu.stop" : "dictation.menu.start", table: .app),
            #selector(startOrStop), enabled: controller.phase != .writing
        )
        _ = add(l10n.string("dictation.menu.type", table: .app), #selector(typeLast), enabled: recent.last != nil)
        guard !recent.texts.isEmpty else { return }
        menu.addItem(.separator())
        let heading = menu.addItem(withTitle: l10n.string("dictation.menu.copy", table: .app), action: nil, keyEquivalent: "")
        heading.isEnabled = false
        for text in recent.texts {
            let item = add(text.count > 50 ? text.prefix(50) + "\u{2026}" : text, #selector(copyItem(_:)))
            item.representedObject = text
            item.toolTip = text
        }
        menu.addItem(.separator())
        _ = add(l10n.string("dictation.menu.clear", table: .app), #selector(clear))
    }

    @objc private func startOrStop() {
        if controller.phase == .recording { controller.finish() } else { controller.start(.voice) }
    }

    @objc private func copyItem(_ item: NSMenuItem) {
        if let text = item.representedObject as? String { Self.copy(text) }
    }

    @objc private func clear() { recent.clear() }
}
