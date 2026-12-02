import AppKit

final class ClaudeWidget: Widget {
    let kind = WidgetKind.claude
    var ticksWhenHidden: Bool { true }

    private(set) var sessions: [ClaudeSession] = []
    private var focusID: String?
    private var lastStates: [String: ClaudeState] = [:]
    /// Dipanggil saat sebuah sesi berubah dari "lagi kerja" ke "selesai".
    var onFinished: ((ClaudeSession) -> Void)?
    private let views = ViewSet<ClaudeView>()
    private let settings: SettingsStore

    init(settings: SettingsStore) { self.settings = settings }

    /// Status paling penting untuk titik di ikon Control Strip. "Selesai" hanya tampil 15 menit.
    var headline: ClaudeState? {
        guard let top = sessions.first else { return nil }
        if top.state == .done && Date().timeIntervalSince1970 - top.updated > 15 * 60 { return nil }
        return top.state == .idle ? nil : top.state
    }

    func makeView() -> WidgetView {
        let v = ClaudeView()
        v.onTap = { [weak self, weak v] p in
            guard let self, let v else { return }
            if v.isNextZone(p) { self.cycle() } else { self.openFocused() }
        }
        views.add(v)
        push()
        return v
    }

    func tick() {
        sessions = ClaudeStore.loadAll()
        for s in sessions where lastStates[s.id] == .working && s.state == .done { onFinished?(s) }
        lastStates = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.state) })
        push()
    }

    /// Ketuk sesi = buka aplikasi tempat sesi itu berjalan. Tanpa info aplikasi: pindah ke sesi berikutnya.
    private func openFocused() {
        guard let s = sessions.first(where: { $0.id == focusID }) ?? sessions.first else { return }
        if let pid = s.appPID {
            AppLauncher.open(pid: pid, fallbackBundleID: s.appBundle)
        } else if let id = s.appBundle {
            AppLauncher.open(bundleID: id)
        } else {
            cycle()
        }
    }

    /// Ketuk = pindah ke sesi berikutnya.
    private func cycle() {
        guard sessions.count > 1 else { return }
        let i = sessions.firstIndex { $0.id == focusID } ?? 0
        focusID = sessions[(i + 1) % sessions.count].id
        push()
    }

    private func push() {
        if !sessions.contains(where: { $0.id == focusID }) { focusID = sessions.first?.id }
        var branch: String?
        if settings.claudeShowBranch, let dir = sessions.first(where: { $0.id == focusID })?.cwd {
            branch = GitInfo.shared.status(for: dir) { [weak self] in self?.push() }?.short
        }
        views.forEach { $0.update(sessions: sessions, focusID: focusID, branch: branch) }
    }
}

final class ClaudeView: WidgetView {
    private var sessions: [ClaudeSession] = []
    private var focus = 0
    private var branch: String?

    init() { super.init(width: 200, minWidth: 156, range: 140...340) }
    required init?(coder: NSCoder) { fatalError() }

    /// Titik-titik sesi di kanan = pindah sesi; selebihnya = buka aplikasinya.
    func isNextZone(_ p: NSPoint) -> Bool { sessions.count > 1 && p.x > bounds.width - 24 }

    func update(sessions: [ClaudeSession], focusID: String?, branch: String? = nil) {
        self.sessions = sessions
        self.branch = branch
        focus = sessions.firstIndex { $0.id == focusID } ?? 0
        animating = sessions.contains { $0.state == .working || $0.state == .waiting }
        needsDisplay = true
    }

    override func drawContent(_ b: NSRect) {
        let t = Animator.now
        let icon = NSPoint(x: 17, y: b.midY)

        guard let s = sessions[safe: focus] else {
            Draw.symbol("sparkle", size: 11, weight: .medium, color: Theme.faint, center: icon)
            Draw.centered("Claude lagi santai", Theme.font(11, .medium), Theme.secondary,
                          x: 32, width: b.width - 40, centerY: b.midY)
            return
        }

        // Kalau ada sesi yang minta izin, seluruh kapsul berdenyut kuning walau yang difokus sesi lain.
        if sessions.contains(where: { $0.state == .waiting }) {
            let phase = CGFloat((sin(t * 4) + 1) / 2)
            let border = NSBezierPath(roundedRect: b.insetBy(dx: 0.75, dy: 0.75), xRadius: Theme.radius, yRadius: Theme.radius)
            border.lineWidth = 1.5
            Theme.amber.withAlphaComponent(0.25 + 0.55 * phase).setStroke()
            border.stroke()
        }

        switch s.state {
        case .working:
            Draw.ring(icon, 6.5, width: 2, color: Theme.track)
            let start = CGFloat((t * 1.4).truncatingRemainder(dividingBy: 1))
            Draw.ring(icon, 6.5, width: 2, color: Theme.coral, from: start, to: start + 0.3)
            if start + 0.3 > 1 { Draw.ring(icon, 6.5, width: 2, color: Theme.coral, from: 0, to: start + 0.3 - 1) }
        case .waiting:
            let phase = CGFloat((sin(t * 4) + 1) / 2)
            Draw.circle(icon, 4 + 4 * phase, Theme.amber.withAlphaComponent(0.35 * (1 - phase)))
            Draw.circle(icon, 4, Theme.amber)
        case .done:
            Draw.symbol("checkmark.circle.fill", size: 13, weight: .semibold, color: Theme.green, center: icon)
        case .idle:
            Draw.symbol("sparkle", size: 11, weight: .medium, color: Theme.secondary, center: icon)
        }

        let multi = sessions.count > 1
        let textWidth = b.width - 32 - (multi ? 30 : 8)
        Draw.line(s.state.title, Theme.font(11, .semibold), s.state.color ?? Theme.text, x: 32, y: 3, width: textWidth)
        let second: String
        if (s.state == .working || s.state == .waiting), let detail = s.detail {
            second = "\(s.project) · \(detail)"
        } else if let branch {
            second = "\(s.project) · \(branch) · \(Self.ago(s.since))"
        } else {
            second = "\(s.project) · \(Self.ago(s.since))"
        }
        Draw.line(second, Theme.font(9.5), Theme.secondary, x: 32, y: 16, width: textWidth)

        if multi {
            // Titik per sesi (maks 5), yang difokus lebih besar.
            let shown = Array(sessions.prefix(5))
            let step: CGFloat = 5.5
            let startY = b.midY - step * CGFloat(shown.count - 1) / 2
            for (i, other) in shown.enumerated() {
                let c = NSPoint(x: b.maxX - 12, y: startY + step * CGFloat(i))
                Draw.circle(c, i == focus ? 2.4 : 1.6, other.state.color ?? Theme.secondary)
            }
        }
    }

    static func ago(_ ts: Double) -> String {
        let s = Date().timeIntervalSince1970 - ts
        if s < 60 { return "baru saja" }
        if s < 3600 { return "\(Int(s / 60)) mnt" }
        return "\(Int(s / 3600)) jam"
    }
}
