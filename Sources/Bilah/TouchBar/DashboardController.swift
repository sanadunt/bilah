import AppKit
import Combine

/// Mengelola bar dashboard (system-modal, tampil di semua aplikasi) dan ikon di Control Strip.
final class DashboardController: NSObject, NSTouchBarDelegate, ObservableObject {
    static let trayID = NSTouchBarItem.Identifier("local.bilah.tray")
    static let dashboardID = NSTouchBarItem.Identifier("local.bilah.dashboard")
    static let overlayID = NSTouchBarItem.Identifier("local.bilah.overlay")

    let settings: SettingsStore
    let available = PrivateTouchBar.isAvailable
    @Published private(set) var isShown = false
    /// Jendela Bilah terbuka: widget tetap di-tick walau dashboard disembunyikan, supaya preview hidup.
    var previewActive = false

    private let claude: ClaudeWidget
    private let pomodoro: PomodoroWidget
    private let runner = ShortcutRunner()
    /// Lagu yang sedang diputar (semua aplikasi lewat MediaRemote, cadangan AppleScript).
    let music = MusicMonitor()
    private let controls: ControlsWidget
    /// Riwayat clipboard (dipakai juga halaman Info di jendela).
    let clipboard = ClipboardWidget()
    private let widgets: [WidgetKind: Widget]

    /// Bar sementara yang menggantikan dashboard: slider (layar/keyboard/volume) atau panel semua pintasan.
    private enum Overlay {
        case slider(SliderKind)
        case panel
        case game
        case alert
    }

    private var overlay: Overlay?
    private var overlayBar: NSTouchBar?
    private weak var sliderView: SliderView?
    private weak var panelView: ShortcutPanelView?
    private weak var gameView: RunGameView?
    private var overlayIdleTimer: Timer?
    private var commandObserver: NSObjectProtocol?

    /// Antrean alert: yang sedang tampil di overlay, lalu sisanya urut prioritas lalu waktu datang.
    private var currentAlert: BarAlert?
    private var pendingAlerts: [BarAlert] = []

    // Wadah bar yang sedang tampil, supaya lebarnya bisa disesuaikan setelah Touch Bar diukur.
    private weak var dashboardContainer: BarContainerView?
    private weak var overlayContainer: BarContainerView?

    private var touchBar: NSTouchBar?
    private var trayItem: NSCustomTouchBarItem?
    private let trayView = TrayView()
    private var timer: Timer?
    private var settingsSub: AnyCancellable?
    private var layoutSignature = ""

    init(settings: SettingsStore) {
        self.settings = settings
        claude = ClaudeWidget(settings: settings)
        pomodoro = PomodoroWidget(settings: settings)
        controls = ControlsWidget(settings: settings, runner: runner)
        widgets = [
            .claude: claude,
            .nowPlaying: NowPlayingWidget(settings: settings, music: music),
            .system: SystemWidget(),
            .pomodoro: pomodoro,
            .clock: ClockWidget(),
            .controls: controls,
            .pet: PetWidget(settings: settings, music: music),
            .prayer: PrayerWidget(settings: settings),
            .calendar: CalendarWidget(),
            .weather: WeatherWidget(settings: settings),
            .network: NetworkWidget(),
            .clipboard: clipboard,
            .badges: BadgesWidget(),
            .dock: DockWidget(settings: settings),
            .claudeUsage: ClaudeUsageWidget(),
            .keys: KeysWidget(settings: settings),
            .scriptStatus: ScriptStatusWidget(),
        ]
        super.init()
        runner.onOpenSlider = { [weak self] kind in self?.openOverlay(.slider(kind)) }
        runner.onOpenGame = { [weak self] in self?.openGame() }
        claude.onFinished = { [weak self] _ in (self?.widgets[.pet] as? PetWidget)?.celebrate() }
        controls.onOpenPanel = { [weak self] in self?.openOverlay(.panel) }
        runner.onColorPicked = { [weak self] color in self?.colorPicked(color) }
    }

    func start() {
        music.start()
        guard available else { return }
        PrivateTouchBar.setCloseBoxVisible(false)

        trayView.onTap = { [weak self] _ in self?.show() }
        let item = NSCustomTouchBarItem(identifier: Self.trayID)
        item.view = trayView
        trayItem = item
        PrivateTouchBar.addTrayItem(item)
        PrivateTouchBar.setControlStripPresence(Self.trayID, true)

        pomodoro.onFinish = { [weak self] in
            guard let self, self.settings.showOnPomodoroEnd, !self.isShown else { return }
            self.show()
        }

        settings.syncApprovalConfig()
        watchApprovals()
        tick()
        rebuild()
        show()

        let t = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)

        settingsSub = settings.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.settingsChanged() }
    }

    func stop() {
        music.stop()
        timer?.invalidate()
        if let bar = overlayBar { PrivateTouchBar.dismiss(bar) }
        if let tb = touchBar { PrivateTouchBar.dismiss(tb) }
        if let item = trayItem {
            PrivateTouchBar.setControlStripPresence(Self.trayID, false)
            PrivateTouchBar.removeTrayItem(item)
        }
    }

    func show() {
        guard let tb = touchBar else { return }
        isShown = true
        // Overlay (alert izin, game, slider) sedang terbuka: tampilkan lagi overlay-nya (mis. setelah tergeser
        // bar lain), jangan ditutupi dashboard. closeOverlay() menampilkan dashboard setelah overlay ditutup.
        if let bar = overlayBar {
            PrivateTouchBar.present(bar, placement: settings.hideControlStrip ? 1 : 0, trayID: Self.trayID)
            return
        }
        PrivateTouchBar.present(tb, placement: settings.hideControlStrip ? 1 : 0, trayID: Self.trayID)
        tick()
        measureRegion()
    }

    private var regionWidth: CGFloat { TouchBarRegion.width(hideControlStrip: settings.hideControlStrip) }

    /// Ukur lebar bar yang benar-benar tampil; kalau beda dengan yang diminta, simpan dan sesuaikan.
    private func measureRegion() {
        let hide = settings.hideControlStrip
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            TouchBarRegion.measure { [weak self] measured in
                guard let self, let measured, measured > 200, hide == self.settings.hideControlStrip else { return }
                LayoutReport.region = measured
                guard abs(measured - self.regionWidth) > 0.5 else { return }
                TouchBarRegion.save(measured, hideControlStrip: hide)
                // Touch Bar tidak selalu menata ulang item yang sudah tampil, jadi bangun ulang dengan lebar yang benar.
                if self.overlay == nil, self.isShown {
                    if let old = self.touchBar { PrivateTouchBar.dismiss(old) }
                    self.rebuild()
                    self.show()
                } else {
                    self.dashboardContainer?.width = measured
                    self.overlayContainer?.width = measured
                }
            }
        }
    }

    func hide() {
        guard let tb = touchBar else { return }
        PrivateTouchBar.minimize(tb)
        isShown = false
        PrivateTouchBar.setControlStripPresence(Self.trayID, true)
    }

    func toggle() { isShown ? hide() : show() }

    private func rebuild() {
        let tb = NSTouchBar()
        tb.delegate = self
        // Satu item selebar Touch Bar berisi tombol ‹ dan semua widget, jadi macOS tidak perlu membuang apa pun.
        tb.defaultItemIdentifiers = [Self.dashboardID]
        touchBar = tb
        layoutSignature = settings.layoutSignature
    }

    /// View widget dengan lebar pilihan pengguna. Dipakai Touch Bar, preview, dan mode Atur tata letak.
    func makeSizedView(_ kind: WidgetKind) -> WidgetView? {
        guard let v = widgets[kind]?.makeView() else { return nil }
        v.applyWidth(settings.width(for: kind))
        return v
    }

    /// View baru untuk preview di jendela; ikut menerima data live dari widget yang sama.
    func makePreviewView(_ kind: WidgetKind) -> WidgetView {
        guard let v = makeSizedView(kind) else { return WidgetView(width: 60) }
        widgets[kind]?.tick()
        return v
    }

    func refreshNow() { tick() }

    // MARK: Overlay (slider dan panel pintasan)

    /// Buka "Kejar Camilan" di Touch Bar.
    func openGame() { openOverlay(.game) }

    private func openOverlay(_ new: Overlay) {
        guard available else { return }
        if case .slider(let kind) = new, !kind.isAvailable { return }
        // Alert yang sedang tampil ditimpa game/slider/panel: kembalikan ke antrean, muncul lagi setelahnya.
        if case .alert = new {} else if let current = currentAlert {
            pendingAlerts.insert(current, at: 0)
            currentAlert = nil
        }
        if let old = overlayBar { PrivateTouchBar.dismiss(old) }
        overlay = new
        let tb = NSTouchBar()
        tb.delegate = self
        tb.defaultItemIdentifiers = [Self.overlayID]
        overlayBar = tb
        PrivateTouchBar.present(tb, placement: settings.hideControlStrip ? 1 : 0, trayID: Self.trayID)
        bumpOverlayIdle()
        measureRegion()
    }

    /// Slider menutup sendiri setelah 3,5 detik tanpa sentuhan (seperti bawaan macOS), panel setelah 10 detik.
    private func bumpOverlayIdle() {
        overlayIdleTimer?.invalidate()
        let seconds: TimeInterval
        switch overlay {
        case .panel: seconds = 10
        case .game: seconds = 45
        case .alert:
            // Alert tanpa batas waktu (mis. izin Claude) tetap tampil sampai dijawab atau ditarik.
            guard let timeout = currentAlert?.timeout else { overlayIdleTimer?.invalidate(); overlayIdleTimer = nil; return }
            seconds = timeout
        default: seconds = 3.5
        }
        let t = Timer(timeInterval: seconds, target: self, selector: #selector(overlayIdle), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
        overlayIdleTimer = t
    }

    @objc private func overlayIdle() {
        if sliderView?.isTracking == true || (gameView?.game.phase == .running) { bumpOverlayIdle(); return }
        if case .alert = overlay { dismissCurrentAlert(); return }
        closeOverlay()
    }

    private func closeOverlay() {
        overlayIdleTimer?.invalidate()
        overlayIdleTimer = nil
        guard let bar = overlayBar else { return }
        overlayBar = nil
        overlay = nil
        currentAlert = nil
        PrivateTouchBar.dismiss(bar)
        // Masih ada alert yang antre: tampilkan berikutnya, bukan dashboard.
        if pumpAlerts() { return }
        if isShown { show() } else { PrivateTouchBar.setControlStripPresence(Self.trayID, true) }
    }

    // MARK: Alert

    /// Tampilkan alert (atau perbarui yang id-nya sama). Menunggu kalau game sedang dimainkan
    /// atau ada alert lain yang lebih penting.
    func post(_ alert: BarAlert) {
        guard available else { return }
        if currentAlert?.id == alert.id {
            currentAlert = alert
            if case .alert = overlay { openOverlay(.alert) }
            return
        }
        pendingAlerts.removeAll { $0.id == alert.id }
        pendingAlerts.append(alert)
        // Alert yang lebih penting menyalip alert biasa yang sedang tampil (yang tersalip antre lagi).
        if let current = currentAlert, alert.priority > current.priority, case .alert = overlay {
            pendingAlerts.insert(current, at: 0)
            currentAlert = nil
        }
        pumpAlerts()
    }

    /// Tarik alert (mis. izin sudah dijawab di terminal). Tidak memanggil onDismiss.
    func withdraw(alertID: String) {
        pendingAlerts.removeAll { $0.id == alertID }
        guard currentAlert?.id == alertID else { return }
        currentAlert = nil
        if case .alert = overlay { closeOverlay() }
    }

    func hasAlert(_ id: String) -> Bool { currentAlert?.id == id || pendingAlerts.contains { $0.id == id } }

    /// true = sebuah alert sedang/baru saja ditampilkan.
    @discardableResult
    private func pumpAlerts() -> Bool {
        if currentAlert != nil, case .alert = overlay { return true }
        guard !pendingAlerts.isEmpty else { return false }
        // Jangan memotong game yang sedang dimainkan; alert tampil setelah game ditutup.
        if case .game = overlay, gameView?.game.phase == .running { return false }
        let i = pendingAlerts.indices.max { (pendingAlerts[$0].priority, -$0) < (pendingAlerts[$1].priority, -$1) }!
        currentAlert = pendingAlerts.remove(at: i)
        openOverlay(.alert)
        return true
    }

    private func dismissCurrentAlert() {
        let alert = currentAlert
        currentAlert = nil
        alert?.onDismiss?()
        closeOverlay()
    }

    private func makeAlertView(_ alert: BarAlert) -> AlertView {
        let v = AlertView(alert: alert, width: regionWidth - 38)
        let shownAt = CACurrentMediaTime()
        v.onHit = { [weak self] hit in
            guard let self, self.currentAlert?.id == alert.id else { return }
            // Alert berikutnya muncul di posisi yang sama: abaikan ketukan dalam 0,7 detik pertama supaya
            // ketuk ganda tidak mengizinkan permintaan yang belum sempat dibaca.
            if !alert.buttons.isEmpty, CACurrentMediaTime() - shownAt < 0.7 { return }
            switch hit {
            case .button(let i):
                self.currentAlert = nil
                alert.buttons[safe: i]?.action()
                self.closeOverlay()
            case .body:
                if let tap = alert.onTap {
                    self.currentAlert = nil
                    tap()
                    self.closeOverlay()
                } else {
                    self.dismissCurrentAlert()
                }
            }
        }
        return v
    }

    private func makeSliderView(_ kind: SliderKind) -> SliderView {
        let v = SliderView(kind: kind, width: regionWidth)
        if let state = kind.read() {
            v.value = state.value
            v.muted = state.muted
        }
        v.onChange = { kind.write($0) }
        v.onInteract = { [weak self] in self?.bumpOverlayIdle() }
        v.onClose = { [weak self] in self?.closeOverlay() }
        v.onIconTap = { [weak v] in
            guard kind == .volume, let v else { return }
            SystemVolume.setMuted(!v.muted)
            v.muted = SystemVolume.isMuted()
        }
        sliderView = v
        return v
    }

    private func makePanelView() -> ShortcutPanelView {
        let actions = settings.panelActions
        let v = ShortcutPanelView(actions: actions, width: regionWidth - 38)
        v.states = ShortcutStates.current(for: actions)
        v.onInteract = { [weak self] in self?.bumpOverlayIdle() }
        commandObserver = NotificationCenter.default.addObserver(forName: CommandRunner.changed, object: nil, queue: .main) {
            [weak v] _ in v?.needsDisplay = true
        }
        v.onRun = { [weak self, weak v] action in
            guard let self else { return false }
            let ok = self.runner.run(action)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                v?.states = ShortcutStates.current(for: actions)
                v?.needsDisplay = true
            }
            return ok
        }
        panelView = v
        return v
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        item.visibilityPriority = .high
        switch id {
        case Self.dashboardID:
            let close = DashboardLeadingView(pageCount: settings.pages.count, current: settings.currentPage)
            close.onCollapse = { [weak self] in self?.hide() }
            close.onNextPage = { [weak self] in self?.settings.turnPage(1) }
            let strip = DashboardStripView(widgets: settings.visibleWidgets.compactMap(makeSizedView),
                                           mode: settings.spacing)
            strip.onSwipe = { [weak self] in self?.settings.turnPage($0) }
            strip.onLayout = { available, content in LayoutReport.write(available: available, content: content) }
            let container = BarContainerView(leading: close, content: strip, width: regionWidth)
            dashboardContainer = container
            item.view = container
        case Self.overlayID:
            switch overlay {
            case .slider(let kind):
                // Slider membawa tombol − + × sendiri: [slider] [−] [+] [×].
                let container = BarContainerView(content: makeSliderView(kind), width: regionWidth)
                overlayContainer = container
                item.view = container
            case .game:
                let close = CloseView(symbol: "xmark")
                close.onTap = { [weak self] _ in self?.closeOverlay() }
                let view = RunGameView(width: regionWidth - 38, pet: settings.pets.first ?? PetConfig.defaults[0],
                                       best: UserDefaults.standard.integer(forKey: "gameBest")) {
                    UserDefaults.standard.set($0, forKey: "gameBest")
                }
                view.onInteract = { [weak self] in self?.bumpOverlayIdle() }
                gameView = view
                let container = BarContainerView(content: view, trailing: close, width: regionWidth)
                overlayContainer = container
                item.view = container
            case .alert:
                guard let alert = currentAlert else { return nil }
                let close = CloseView(symbol: "xmark")
                let shownAt = CACurrentMediaTime()
                close.onTap = { [weak self] _ in
                    // Sama dengan tombol alert: ketuk ganda tidak boleh ikut menutup alert berikutnya.
                    if !alert.buttons.isEmpty, CACurrentMediaTime() - shownAt < 0.7 { return }
                    self?.dismissCurrentAlert()
                }
                let container = BarContainerView(content: makeAlertView(alert), trailing: close, width: regionWidth)
                overlayContainer = container
                item.view = container
            case .panel:
                let close = CloseView(symbol: "xmark")
                close.onTap = { [weak self] _ in self?.closeOverlay() }
                let container = BarContainerView(content: makePanelView(), trailing: close, width: regionWidth)
                overlayContainer = container
                item.view = container
            case nil:
                return nil
            }
        default:
            return nil
        }
        return item
    }

    @objc private func tick() {
        let visible = Set(settings.visibleWidgets)
        let live = isShown || previewActive
        for (kind, widget) in widgets where widget.ticksWhenHidden || (live && visible.contains(kind)) {
            widget.tick()
        }
        trayView.state = claude.headline
        trackRest()
        syncApprovals()
        for notice in ScriptBridge.takeNotices() { postNotice(notice) }

        // Ikuti perubahan dari tombol keyboard saat overlay terbuka.
        if let v = sliderView, !v.isTracking, case .slider(let kind) = overlay, let state = kind.read() {
            v.value = state.value
            v.muted = state.muted
        }
        if let v = panelView, case .panel = overlay {
            v.states = ShortcutStates.current(for: settings.panelActions)
            v.needsDisplay = true
        }
    }

    // MARK: Izin Claude dari Touch Bar

    /// Permintaan yang sudah dijadikan alert (id permintaan).
    private var shownApprovals: Set<String> = []
    /// Sudah dijawab/ditutup pengguna di Touch Bar: jangan dimunculkan lagi walau filenya belum hilang.
    private var handledApprovals: Set<String> = []
    private var approvalWatcher: DispatchSourceFileSystemObject?

    /// Pantau folder permintaan supaya alert muncul seketika, tidak menunggu tick berikutnya.
    private func watchApprovals() {
        let dir = ClaudeApproval.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.syncApprovals() }
        source.setCancelHandler { close(fd) }
        source.resume()
        approvalWatcher = source
    }

    private func syncApprovals() {
        let pending = settings.claudeApprovals ? ClaudeApproval.pending() : []
        let ids = Set(pending.map(\.id))
        // Sudah dijawab di terminal, hook-nya habis waktu, atau fitur dimatikan.
        for gone in shownApprovals.subtracting(ids) { withdraw(alertID: "approval-" + gone) }
        shownApprovals.formIntersection(ids)
        handledApprovals.formIntersection(ids)
        for request in pending where !handledApprovals.contains(request.id) {
            // Baru, atau alert-nya sempat hilang (jaga-jaga): tampilkan.
            guard !shownApprovals.contains(request.id) || !hasAlert("approval-" + request.id) else { continue }
            shownApprovals.insert(request.id)
            post(approvalAlert(request))
        }
    }

    private func approvalAlert(_ r: ClaudeApprovalRequest) -> BarAlert {
        func answer(_ a: ClaudeApproval.Answer) -> () -> Void {
            { [weak self] in
                self?.handledApprovals.insert(r.id)
                ClaudeApproval.answer(r.id, a)
            }
        }
        var buttons = [BarAlert.Button(title: "Tolak", tint: Theme.red, action: answer(.deny))]
        if r.canAlways {
            buttons.append(BarAlert.Button(title: "Selalu", tint: Theme.teal, action: answer(.always)))
        }
        buttons.append(BarAlert.Button(title: "Izinkan", tint: Theme.green, action: answer(.allow)))
        var detail = r.detail
        if let rule = r.alwaysLabel, !rule.isEmpty { detail += "  ·  Selalu = “\(rule)”" }
        return BarAlert(
            id: "approval-" + r.id, symbol: "hand.raised.fill", tint: Theme.amber,
            title: "Claude minta izin · \(r.project)", detail: detail, buttons: buttons, priority: .high, timeout: nil,
            onTap: { [weak self] in
                // Ketuk badan alert: buka terminal/aplikasi sesi itu dan jawab di sana.
                self?.handledApprovals.insert(r.id)
                ClaudeApproval.answer(r.id, .skip)
                if let pid = r.appPID { AppLauncher.open(pid: pid, fallbackBundleID: r.appBundle) }
                else if let id = r.appBundle { AppLauncher.open(bundleID: id) }
            },
            onDismiss: { [weak self] in
                self?.handledApprovals.insert(r.id)
                ClaudeApproval.answer(r.id, .skip)
            })
    }

    // MARK: Kabar dari skrip dan pemilih warna

    private func postNotice(_ n: ScriptNotice) {
        let tint = ScriptBridge.color(n.color) ?? Theme.blue
        let symbol = n.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil ? nil : $0 }
            ?? "bell.badge.fill"
        post(BarAlert(id: "notify-" + UUID().uuidString, symbol: symbol, tint: tint, title: n.title, detail: n.detail,
                      priority: .normal, timeout: min(600, max(2, n.seconds ?? 8))))
    }

    private func colorPicked(_ color: NSColor) {
        let text = settings.colorFormat.format(color)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        post(BarAlert(id: "color", symbol: "eyedropper.halffull", tint: Theme.teal, title: "Warna tersalin",
                      detail: text, priority: .normal, timeout: 4, swatch: color.usingColorSpace(.sRGB) ?? color))
    }

    // MARK: Pengingat istirahat

    /// Detik kerja tanpa jeda. Diam ≥ 5 menit dihitung sudah istirahat.
    private var activeSeconds = 0

    private func trackRest() {
        guard settings.restReminder, available else { activeSeconds = 0; return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle >= 5 * 60 { activeSeconds = 0; return }
        if idle < 90 { activeSeconds += 1 }
        guard activeSeconds >= settings.restInterval * 60 else { return }
        activeSeconds = 0
        (widgets[.pet] as? PetWidget)?.celebrate()
        post(BarAlert(id: "rest", symbol: "figure.walk", tint: Theme.teal, title: "Waktunya istirahat 💧",
                      detail: "Sudah \(settings.restInterval) menit kerja. Minum, regangkan badan, dan istirahatkan mata sebentar.",
                      priority: .low, timeout: 20))
    }

    @objc private func appActivated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        applyAppProfile(app?.bundleIdentifier)
        if isShown && settings.reassertOnAppSwitch { show() }
    }

    /// Halaman yang tampil sebelum profil aplikasi mengambil alih, untuk dikembalikan setelahnya.
    private var pageBeforeProfile: Int?

    /// Profil per aplikasi: buka halaman milik aplikasi yang aktif; kembali ke halaman semula saat pindah ke aplikasi lain.
    private func applyAppProfile(_ bundleID: String?) {
        guard settings.autoPageSwitch, settings.pages.count > 1, bundleID != Bundle.main.bundleIdentifier else { return }
        if let id = bundleID, let pageID = settings.appPages[id],
           let index = settings.pages.firstIndex(where: { $0.id == pageID }) {
            if pageBeforeProfile == nil { pageBeforeProfile = settings.currentPage }
            settings.showPage(index)
        } else if let back = pageBeforeProfile {
            pageBeforeProfile = nil
            settings.showPage(back)
        }
    }

    private func settingsChanged() {
        guard available, settings.layoutSignature != layoutSignature else { return }
        let wasShown = isShown
        if let old = touchBar { PrivateTouchBar.dismiss(old) }
        rebuild()
        if wasShown { show() } else { PrivateTouchBar.setControlStripPresence(Self.trayID, true) }
    }
}

/// Catatan kecil lebar strip yang benar-benar diberikan Touch Bar, untuk diagnosis
/// (~/Library/Application Support/Bilah/layout.json).
enum LayoutReport {
    /// Lebar Touch Bar terukur terakhir (dari Accessibility).
    static var region: CGFloat?

    static func write(available: CGFloat, content: CGFloat) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bilah", isDirectory: true)
        let report: [String: Any] = [
            "version": Updater.currentVersion,
            "stripWidth": Double(available),
            "contentWidth": Double(content),
            "scrollable": content > available + 0.5,
            "measuredRegion": region.map { Double($0) } ?? NSNull(),
            "updated": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("layout.json"), options: .atomic)
    }
}
