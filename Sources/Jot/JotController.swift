import AppKit
import JotCore
import Sparkle

final class JotController: NSObject, NSWindowDelegate, NSTextViewDelegate, NSMenuDelegate {
    let store: NoteStore
    let hotKey = HotKey()
    let updater = Updater.make()
    private(set) var panel: JotPanel!
    private(set) var editor: EditorView!
    private(set) var commands: [Command] = []
    private(set) var hotKeyOK = true
    private var scrollView: NSScrollView!
    private(set) var banner: NSTextField!
    private var contentStack: NSStackView!
    private var statusItem: NSStatusItem!
    private var keyMonitor: Any?
    private(set) var toolbar: ToolbarView!
    private(set) var palette: PaletteView!
    private lazy var settingsWindow = SettingsWindowController(controller: self)

    func openSettings() { settingsWindow.present() }
    /// Per-tab undo, so ⌘Z after a tab switch never replays another note's ranges.
    private let undoManagers = (0..<NoteStore.tabCount).map { _ in UndoManager() }
    private var selections = Array(repeating: NSRange(location: 0, length: 0), count: NoteStore.tabCount)

    var activeTab: Int { store.state.activeTab }

    init(store: NoteStore) {
        self.store = store
        super.init()
    }

    /// `showing: false` leaves jot in the menu bar without a window or focus until the hotkey.
    func start(showing: Bool) {
        NSApp.mainMenu = MainMenu.build()
        build()
        buildStatusItem()
        hotKey.onPress = { [weak self] in self?.toggle() }
        registerHotKey()
        installKeyMonitor()
        if showing { show() }
    }

    /// The panel, editor, toolbar and palette, loaded with the active tab and never shown: what
    /// `start` puts on screen, and all a test needs. No status item, hotkey or key monitor.
    func build() {
        buildPanel()
        rebuildCommands()
        toolbar = ToolbarView(lookup: { [unowned self] id in self.commands.first { $0.id == id } },
                              run: { [unowned self] id in self.run(id) })
        toolbar.tabs.onSelect = { [unowned self] in self.selectTab($0) }
        toolbar.tabs.populateMenu = { [unowned self] i, menu in
            let pinned = self.store.state.pinned[i]
            menu.addItem(withTitle: pinned ? "Unpin" : "Pin", action: #selector(self.pinFromMenu(_:)), keyEquivalent: "").tag = i
            menu.items.forEach { $0.target = self }
        }
        insertChromeRow(toolbar)
        palette = PaletteView(commands: { [unowned self] in self.commands },
                              perform: { [unowned self] in self.perform($0) })
        palette.onClose = { [unowned self] in self.panel.makeFirstResponder(self.editor) }
        palette.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(palette)
        NSLayoutConstraint.activate([
            palette.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 36),
            palette.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            palette.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.8),
            palette.heightAnchor.constraint(equalToConstant: 280),
        ])
        store.onSaveResult = { [weak self] in self?.showSaveError($0) }
        store.onConflictCopy = { [weak self] in self?.showConflictCopy($0) }
        if let kept = store.unreadableState {
            Log.app.error("state.json unreadable; kept as \(kept.lastPathComponent, privacy: .public)")
            notice = "state.json couldn't be read, so jot started with default settings; it is kept as \(kept.lastPathComponent)."
            refreshBanner()
        }
        if !store.unreadableNotes.isEmpty {
            let names = store.unreadableNotes.map(\.lastPathComponent).joined(separator: ", ")
            Log.app.error("unreadable notes: \(names, privacy: .public)")
            notice = "\(names) couldn't be read, so jot shows it empty; a save keeps the file or stops first."
            refreshBanner()
        }
        applySettingsToEditor()
        loadTab(activeTab)
    }

    func rebuildCommands() { commands = makeCommands() }

    // MARK: Session

    /// The state `PanelSession`'s decisions read, as it is now.
    var session: PanelSession {
        PanelSession(visible: panel.isVisible, appActive: NSApp.isActive, paletteOpen: palette.isOpen, activeTab: activeTab)
    }

    func toggle() { carryOut(session.toggle()) }
    func show() { carryOut(session.show()) }
    func hide() { carryOut(session.hide()) }
    /// The save before quitting: false when it failed, with the banner saying so and a retry
    /// scheduled, so the caller keeps the app (and the edits only it holds) alive.
    func saveForQuit() -> Bool {
        store.setText(editor.string, tab: activeTab)
        do {
            try store.flush()
            return true
        } catch {
            store.flushReportingResult()
            return false
        }
    }
    func openPalette() { carryOut(session.openPalette()) }
    func selectTab(_ i: Int) { carryOut(session.selectTab(i)) }

    /// Performs a `PanelSession` decision's effects in order; `command` is what `.runCommand` runs.
    private func carryOut(_ effects: [PanelSession.Effect], command: Command? = nil) {
        for effect in effects {
            switch effect {
            case .pickUpOutsideEdit:
                guard store.reloadIfChangedOnDisk(activeTab) else { continue }
                discardUndo(activeTab)
                loadTab(activeTab)
            case .activateApp:
                // activate(ignoringOtherApps:) rather than the cooperative activate(): an accessory
                // app summoned by a hotkey is not handed activation by the frontmost app.
                NSApp.activate(ignoringOtherApps: true)
            case .centre: centreOnCursor()
            case .orderFront: panel.makeKeyAndOrderFront(nil)
            case .focusEditor: panel.makeFirstResponder(editor)
            case .openPalette: palette.open()
            case .closePalette: palette.close()
            case .writeBack: store.setText(editor.string, tab: activeTab)
            case .flush: store.flushReportingResult()
            case .orderOut: panel.orderOut(nil)
            case .hideApp: NSApp.hide(nil)
            case .rememberSelection: rememberSelection()
            case .switchTo(let i):
                notice = nil
                refreshBanner()
                store.updateState { $0.activeTab = i }
                if store.reloadIfChangedOnDisk(i) { discardUndo(i) }
                loadTab(i)
            case .refreshChrome: refreshChrome()
            case .runCommand:
                guard let command else { continue }
                if command.disabledReason() == nil { command.run() } else { NSSound.beep() }
            }
        }
    }

    // MARK: Hotkey + settings

    func registerHotKey() {
        hotKeyOK = hotKey.register(store.state.settings.hotKey)
        if !hotKeyOK {
            Log.app.error("macOS refused the hotkey \(String(describing: self.store.state.settings.hotKey), privacy: .public)")
        }
        refreshStatusItem()
    }

    func updateSettings(_ change: (inout JotSettings) -> Void) {
        let before = store.state.settings
        store.updateState { change(&$0.settings) }
        if store.state.settings.hotKey != before.hotKey { registerHotKey() }
        applySettingsToEditor()
    }

    func applySettingsToEditor() {
        let s = store.state.settings
        editor.applyFont(family: s.fontFamily, size: s.fontSize)
        editor.indentWidth = s.indentWidth
        editor.isContinuousSpellCheckingEnabled = s.spellcheck
    }

    // MARK: Tabs

    func loadTab(_ i: Int) {
        // Close any open typing-undo group before the buffer changes under it.
        editor.breakUndoCoalescing()
        editor.string = store.text(i)
        let length = (editor.string as NSString).length
        let saved = selections[i]
        let location = min(saved.location, length)
        editor.setSelectedRange(NSRange(location: location, length: min(saved.length, length - location)))
        editor.wraps = store.state.wrap[i]
        editor.scrollRangeToVisible(editor.selectedRange())
        refreshChrome()
    }

    func togglePin(_ i: Int) {
        store.updateState { $0.pinned[i].toggle() }
        refreshChrome()
    }

    @objc private func pinFromMenu(_ sender: NSMenuItem) { togglePin(sender.tag) }

    func refreshChrome() {
        guard let toolbar else { return }
        let texts = (0..<NoteStore.tabCount).map(store.text)
        toolbar.tabs.update(labels: texts.enumerated().map { NoteLabel.make(text: $1, index: $0) },
                            empty: texts.map(\.isEmpty), pinned: store.state.pinned, active: activeTab)
        toolbar.update(wraps: store.state.wrap[activeTab])
    }

    func toggleWrap() {
        let tab = activeTab
        store.updateState { $0.wrap[tab].toggle() }
        editor.wraps = store.state.wrap[tab]
        refreshChrome()
    }

    func promptSplit() {
        let alert = NSAlert()
        alert.messageText = "Split on delimiter"
        alert.addButton(withTitle: "Split")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: ",")
        field.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let delimiter = field.stringValue
            self.editor.transform { TextActions.split($0, on: delimiter) }
        }
    }

    func rememberSelection() { selections[activeTab] = editor.selections[0] }

    func discardUndo(_ tab: Int) { undoManagers[tab].removeAllActions() }

    // MARK: Commands

    func perform(_ command: Command) {
        Log.app.info("command \(command.id, privacy: .public)")
        carryOut(session.command(), command: command)
    }

    func run(_ id: String) {
        guard let command = commands.first(where: { $0.id == id }) else { return }
        perform(command)
    }

    /// Returns true when the event was consumed.
    func handleKey(_ event: NSEvent) -> Bool {
        let combo = KeyCombo(event: event)
        switch KeyRouting.route(paletteOpen: palette.isOpen, paletteFocused: palette.hasFocus,
                                editorFocused: panel.firstResponder === editor, composing: editor.hasMarkedText()) {
        case .palette:
            return palette.handleKey(combo)
        case .closePalette:
            palette.close()
            return handleKey(event)
        case .passThrough:
            return false
        case .commands:
            guard let command = commands.first(where: { $0.keys.contains(combo) }) else { return false }
            perform(command)
            return true
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    // MARK: Panel

    private func buildPanel() {
        let frame = store.state.panelFrame.map(NSRectFromString) ?? NSRect(x: 0, y: 0, width: 640, height: 480)
        panel = JotPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.title = "jot"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 200, height: 200)
        panel.delegate = self

        banner = NSTextField(labelWithString: "")
        banner.drawsBackground = true
        banner.backgroundColor = .systemRed
        banner.textColor = .white
        banner.isHidden = true

        scrollView = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        editor = EditorView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        editor.configurePlain()
        editor.delegate = self
        scrollView.documentView = editor

        contentStack = NSStackView(views: [banner, scrollView])
        contentStack.orientation = .vertical
        contentStack.spacing = 0
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            banner.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
        ])
        panel.contentView = content
    }

    /// Inserts a full-width row above the editor.
    func insertChromeRow(_ view: NSView) {
        contentStack.insertArrangedSubview(view, at: 1)
        view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func centreOnCursor() {
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(cursor, $0.frame, false) }) ?? NSScreen.main
        else { return }
        panel.setFrame(PanelPlacement.frame(size: panel.frame.size, centredOn: cursor, within: screen.visibleFrame),
                       display: false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }
    func windowDidBecomeKey(_ notification: Notification) { carryOut(session.becameKey()) }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidResize(_ notification: Notification) { saveFrame() }
    private func saveFrame() {
        let frame = NSStringFromRect(panel.frame)
        store.updateState { $0.panelFrame = frame }
    }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManagers[activeTab] }

    // MARK: Editor delegate

    func undoManager(for view: NSTextView) -> UndoManager? { undoManagers[activeTab] }

    func textDidChange(_ notification: Notification) {
        store.setText(editor.string, tab: activeTab)
        refreshChrome()
    }

    /// The banner shows a failing save over a notice; each is set and cleared on its own, so a
    /// save that succeeds never clears a notice that save raised.
    private var saveError: String?
    private var notice: String?

    private func refreshBanner() {
        let text = saveError ?? notice
        banner.stringValue = text.map { "  " + $0 } ?? ""
        banner.isHidden = text == nil
    }

    private func showSaveError(_ error: Error?) {
        if let error { Log.app.error("save failed: \(String(describing: error), privacy: .public)") }
        saveError = error == nil ? nil : "Can't save to \(store.folder.path) — retrying. Your edits are kept."
        refreshBanner()
    }

    /// A notice stays until the next tab switch.
    private func showConflictCopy(_ copy: URL) {
        Log.app.error("a note changed outside jot; kept as \(copy.lastPathComponent, privacy: .public)")
        notice ="This note changed outside jot; that version is kept as \(copy.lastPathComponent)."
        refreshBanner()
    }

    // MARK: Status item

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshStatusItem()
    }

    func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let hotKey = store.state.settings.hotKey.display
        button.image = NSImage(systemSymbolName: hotKeyOK ? "note.text" : "exclamationmark.triangle",
                               accessibilityDescription: "jot")
        button.toolTip = hotKeyOK ? "jot (\(hotKey))" : "jot: \(hotKey) is taken — choose another in Settings"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Show jot  \(store.state.settings.hotKey.display)", action: #selector(showFromMenu), keyEquivalent: "").target = self
        if !hotKeyOK {
            let warning = NSMenuItem(title: "\(store.state.settings.hotKey.display) is taken — choose another in Settings", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
        }
        for group in Command.Group.allCases where group != .app {
            menu.addItem(.separator())
            let parent = NSMenuItem(title: group.rawValue, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.autoenablesItems = false
            commands.filter { $0.group == group }.forEach { sub.addItem(CommandMenuItem($0, perform: perform)) }
            parent.submenu = sub
            menu.addItem(parent)
        }
        menu.addItem(.separator())
        commands.filter { $0.group == .app && $0.id != "hide" }.forEach { menu.addItem(CommandMenuItem($0, perform: perform)) }
    }

    @objc private func showFromMenu() { show() }
}
