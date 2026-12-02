import AppKit

/// Satu jendela limit Claude Code (5 jam atau 7 hari).
struct ClaudeUsageWindow: Codable, Equatable {
    var percent: Double
    /// Detik epoch saat jendela ini reset.
    var resets: Double
    /// Sesi yang terakhir melaporkan angka ini; sesi yang sama boleh menurunkannya (mis. setelah upgrade paket).
    var session: String?
}

/// Data terakhir dari statusLine Claude Code untuk satu akun (folder konfigurasi).
struct ClaudeUsageSnapshot: Codable, Equatable {
    var account: String
    var fiveHour: ClaudeUsageWindow?
    var sevenDay: ClaudeUsageWindow?
    var model: String?
    var updated: Double

    /// Jendela yang sudah lewat waktu reset-nya tidak berlaku lagi (angkanya kembali 0 di sisi Claude).
    func valid(now: Double = Date().timeIntervalSince1970) -> ClaudeUsageSnapshot {
        var s = self
        if let w = s.fiveHour, w.resets <= now { s.fiveHour = nil }
        if let w = s.sevenDay, w.resets <= now { s.sevenDay = nil }
        return s
    }
}

enum ClaudeUsage {
    static var directory: URL {
        ClaudeStore.directory.deletingLastPathComponent().appendingPathComponent("claude-usage", isDirectory: true)
    }

    private static func file(_ account: String) -> URL {
        let safe = String(account.unicodeScalars.prefix(60).map {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "_"
        })
        return directory.appendingPathComponent(safe + ".json")
    }

    /// Semua akun, yang terbaru dulu. Data lebih dari 8 hari diabaikan.
    static func loadAll(now: Double = Date().timeIntervalSince1970) -> [ClaudeUsageSnapshot] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(ClaudeUsageSnapshot.self, from: $0) } }
            .filter { now - $0.updated < 8 * 86400 }
            .map { $0.valid(now: now) }
            .sorted { $0.updated > $1.updated }
    }

    /// Nama akun dari folder konfigurasi: ~/.claude → "utama", ~/.claude-kerja → "kerja".
    static func accountName(forConfigDir dir: String) -> String {
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).standardizedFileURL
        let name = url.lastPathComponent
        let inHome = url.deletingLastPathComponent().path == URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        if inHome && (name == ".claude" || name.isEmpty) { return "utama" }
        if inHome && name.hasPrefix(".claude-") {
            let short = String(name.dropFirst(".claude-".count))
            if !short.isEmpty && short != "utama" { return short }
        }
        // Folder lain: sertakan folder induknya supaya tidak bentrok dengan akun di ~/.claude*.
        return url.deletingLastPathComponent().lastPathComponent + "-" + name
    }

    // MARK: Mode `Bilah statusline`

    /// Dipanggil Claude Code sebagai statusLine. Simpan rate_limits, lalu jalankan statusLine lama pengguna
    /// (kalau ada) dengan input yang sama dan teruskan outputnya, jadi baris status di terminal tidak berubah.
    static func runStatusLine(_ args: [String]) -> Int32 {
        // Perintah lanjutan yang tidak membaca stdin tidak boleh membuat proses ini mati karena SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        // Akun ditentukan folder konfigurasi yang benar-benar dipakai sesi ini (CLAUDE_CONFIG_DIR),
        // bukan dari file tempat statusLine dipasang (settings proyek bisa dipakai banyak akun).
        let account = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map(accountName(forConfigDir:))
            ?? value(after: "--akun", in: args) ?? "utama"
        let snapshot = record(json, account: account)

        if let encoded = value(after: "--chain", in: args), let data = Data(base64Encoded: encoded),
           let command = String(data: data, encoding: .utf8), !command.isEmpty {
            return runChained(command, input: input)
        }
        print(defaultLine(json, snapshot: snapshot))
        return 0
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }

    @discardableResult
    static func record(_ json: [String: Any], account: String) -> ClaudeUsageSnapshot {
        let sessionID = json["session_id"] as? String
        func window(_ key: String) -> ClaudeUsageWindow? {
            guard let w = (json["rate_limits"] as? [String: Any])?[key] as? [String: Any],
                  let pct = (w["used_percentage"] as? NSNumber)?.doubleValue,
                  let resets = (w["resets_at"] as? NSNumber)?.doubleValue else { return nil }
            return ClaudeUsageWindow(percent: pct, resets: resets, session: sessionID)
        }
        // Banyak sesi menulis ke akun yang sama, dan sesi yang diam terus mengirim angka lamanya
        // (refreshInterval). Gabungkan per jendela: ambil jendela yang lebih baru, atau angka yang lebih besar
        // untuk jendela yang sama (pemakaian dalam satu jendela hanya naik).
        var s = (try? Data(contentsOf: file(account))).flatMap { try? JSONDecoder().decode(ClaudeUsageSnapshot.self, from: $0) }
            ?? ClaudeUsageSnapshot(account: account, updated: 0)
        let now = Date().timeIntervalSince1970
        var accepted = false
        func merge(_ stored: ClaudeUsageWindow?, _ incoming: ClaudeUsageWindow?) -> ClaudeUsageWindow? {
            guard let incoming, incoming.resets > now else { return stored }
            guard let stored, stored.resets > now else { accepted = true; return incoming }
            if incoming.resets > stored.resets + 60 { accepted = true; return incoming }
            if abs(incoming.resets - stored.resets) <= 60 {
                // Angka sama persis dari sesi yang diam: bukan data baru (jangan perbarui waktu).
                if incoming.percent == stored.percent { return stored }
                // Naik = pemakaian bertambah. Turun hanya dipercaya dari sesi yang sama (upgrade paket/login ulang).
                if incoming.percent > stored.percent || (incoming.session != nil && incoming.session == stored.session) {
                    accepted = true
                    return incoming
                }
                return stored
            }
            return stored // jendela lama dari sesi yang sudah diam
        }
        s.fiveHour = merge(s.fiveHour, window("five_hour"))
        s.sevenDay = merge(s.sevenDay, window("seven_day"))
        if accepted { s.updated = now }
        if let model = (json["model"] as? [String: Any])?["display_name"] as? String { s.model = model }
        if s.updated > 0 {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(s) { try? data.write(to: file(account), options: .atomic) }
        }
        return s.valid()
    }

    private static func runChained(_ command: String, input: Data) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.standardError
        do { try p.run() } catch { return 1 }
        // Tulis stdin di latar sambil membaca stdout, supaya input/output besar tidak saling menunggu.
        let writer = stdin.fileHandleForWriting
        DispatchQueue.global().async {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        // Claude bisa sudah menutup pipa (update baru membatalkan yang lama): jangan sampai crash.
        try? FileHandle.standardOutput.write(contentsOf: out)
        return p.terminationStatus
    }

    /// Baris status sederhana kalau sebelumnya tidak ada statusLine: "Opus · 5j 23% · 7h 41%".
    static func defaultLine(_ json: [String: Any], snapshot: ClaudeUsageSnapshot) -> String {
        var parts: [String] = []
        if let model = snapshot.model { parts.append(model) }
        if let ctx = ((json["context_window"] as? [String: Any])?["used_percentage"] as? NSNumber)?.intValue {
            parts.append("konteks \(ctx)%")
        }
        if let w = snapshot.fiveHour { parts.append("5j \(Int(w.percent.rounded()))%") }
        if let w = snapshot.sevenDay { parts.append("7h \(Int(w.percent.rounded()))%") }
        return parts.joined(separator: " · ")
    }

    /// "42 mnt", "2j 10m", "3h 4j".
    static func countdown(to ts: Double, now: Double = Date().timeIntervalSince1970) -> String {
        let s = max(0, Int(ts - now))
        if s < 3600 { return "\(max(1, s / 60)) mnt" }
        if s < 86400 { return s % 3600 / 60 == 0 ? "\(s / 3600)j" : "\(s / 3600)j \(s % 3600 / 60)m" }
        return s % 86400 / 3600 == 0 ? "\(s / 86400)h" : "\(s / 86400)h \(s % 86400 / 3600)j"
    }
}

/// Memasang `Bilah statusline` di settings.json Claude Code sambil menyimpan statusLine lama sebagai rantai.
enum StatusLineConfig {
    private static func load(_ settings: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: settings), !data.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func isBilah(_ command: String?) -> Bool {
        guard let command else { return false }
        return command.contains("Bilah") && command.contains(" statusline")
    }

    private static func currentCommand(_ settings: URL) -> String? {
        (load(settings)?["statusLine"] as? [String: Any])?["command"] as? String
    }

    /// Terpasang untuk executable Bilah yang sekarang.
    static func isInstalled(in settings: URL) -> Bool {
        currentCommand(settings)?.hasPrefix(quote(HookConfig.currentExecutable) + " statusline ") ?? false
    }

    /// Milik Bilah tapi menunjuk ke path lama (app dipindah): baris status di terminal bisa kosong. Perlu Perbarui.
    static func needsUpdate(in settings: URL) -> Bool {
        isBilah(currentCommand(settings)) && !isInstalled(in: settings)
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Perintah statusLine lama yang diteruskan (nil = tidak ada).
    static func chainedCommand(in settings: URL) -> String? {
        guard let command = (load(settings)?["statusLine"] as? [String: Any])?["command"] as? String else { return nil }
        guard isBilah(command) else { return command }
        guard let r = command.range(of: "--chain '") else { return nil }
        let rest = command[r.upperBound...]
        guard let end = rest.firstIndex(of: "'") else { return nil }
        return Data(base64Encoded: String(rest[..<end])).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func command(account: String, chain: String?) -> String {
        var cmd = quote(HookConfig.currentExecutable) + " statusline --akun " + quote(account)
        if let chain, !chain.isEmpty { cmd += " --chain '" + Data(chain.utf8).base64EncodedString() + "'" }
        return cmd
    }

    static func install(into settings: URL) throws {
        guard var root = load(settings) else {
            throw NSError(domain: "Bilah", code: 1, userInfo: [NSLocalizedDescriptionKey: "settings.json bukan objek JSON."])
        }
        try backup(settings)
        var line = root["statusLine"] as? [String: Any] ?? ["type": "command"]
        let existing = line["command"] as? String
        let chain = isBilah(existing) ? chainedCommand(in: settings) : existing
        line["type"] = "command"
        line["command"] = command(account: ClaudeUsage.accountName(forConfigDir: settings.deletingLastPathComponent().path),
                                  chain: chain)
        root["statusLine"] = line
        try write(root, to: settings)
    }

    /// Kembalikan statusLine lama (atau hapus kalau dulu tidak ada).
    static func uninstall(from settings: URL) throws {
        guard var root = load(settings), var line = root["statusLine"] as? [String: Any],
              isBilah(line["command"] as? String) else { return }
        try backup(settings)
        if let chain = chainedCommand(in: settings) {
            line["command"] = chain
            root["statusLine"] = line
        } else {
            root["statusLine"] = nil
        }
        try write(root, to: settings)
    }

    private static func backup(_ settings: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: settings.path) else { return }
        let backup = settings.appendingPathExtension("bilah-backup")
        try? fm.removeItem(at: backup)
        try fm.copyItem(at: settings, to: backup)
    }

    private static func write(_ root: [String: Any], to settings: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: settings, options: .atomic)
    }
}

// MARK: - Widget

final class ClaudeUsageWidget: Widget {
    let kind = WidgetKind.claudeUsage
    private let views = ViewSet<ClaudeUsageView>()
    private var snapshots: [ClaudeUsageSnapshot] = []
    private var index = 0

    func makeView() -> WidgetView {
        let v = ClaudeUsageView()
        v.onTap = { [weak self] _ in
            guard let self, self.snapshots.count > 1 else { return }
            self.index = (self.index + 1) % self.snapshots.count
            self.push()
        }
        views.add(v)
        tick()
        return v
    }

    func tick() {
        let fresh = ClaudeUsage.loadAll()
        // Pertahankan akun yang sedang dipilih walau urutannya berubah.
        let current = snapshots[safe: index]?.account
        snapshots = fresh
        index = current.flatMap { name in fresh.firstIndex { $0.account == name } } ?? 0
        push()
    }

    private func push() {
        let s = snapshots[safe: index]
        let count = snapshots.count
        let i = index
        views.forEach { $0.update(snapshot: s, index: i, count: count) }
    }
}

final class ClaudeUsageView: WidgetView {
    private var snapshot: ClaudeUsageSnapshot?
    private var index = 0
    private var count = 0

    init() { super.init(width: 196, minWidth: 160, range: 150...320) }
    required init?(coder: NSCoder) { fatalError() }

    func update(snapshot: ClaudeUsageSnapshot?, index: Int, count: Int) {
        self.snapshot = snapshot
        self.index = index
        self.count = count
        needsDisplay = true
    }

    static func color(_ pct: Double) -> NSColor {
        pct >= 90 ? Theme.red : pct >= 70 ? Theme.amber : Theme.green
    }

    override func drawContent(_ b: NSRect) {
        let icon = NSPoint(x: 15, y: b.midY)
        guard let s = snapshot, s.fiveHour != nil || s.sevenDay != nil else {
            Draw.symbol("gauge.with.dots.needle.50percent", size: 12, weight: .medium, color: Theme.faint, center: icon)
            let text = snapshot == nil ? "Kuota Claude: pasang di jendela Bilah" : "Kuota Claude: belum ada data"
            Draw.centered(text, Theme.font(10), Theme.secondary, x: 28, width: b.width - 32, centerY: b.midY)
            return
        }
        let worst = max(s.fiveHour?.percent ?? 0, s.sevenDay?.percent ?? 0)
        Draw.symbol("gauge.with.dots.needle.50percent", size: 12, weight: .medium, color: Self.color(worst), center: icon)

        let stale = Date().timeIntervalSince1970 - s.updated > 3 * 3600
        let multi = count > 1
        let right = b.width - (multi ? 14 : 6)
        row(label: "5 jam", window: s.fiveHour, y: 3, right: right, stale: stale)
        row(label: "Minggu", window: s.sevenDay, y: 16, right: right, stale: stale)

        if multi {
            let step: CGFloat = 5.5
            let shown = min(count, 4)
            let y0 = b.midY - step * CGFloat(shown - 1) / 2
            for i in 0..<shown {
                Draw.circle(NSPoint(x: b.maxX - 7, y: y0 + step * CGFloat(i)), i == index ? 2.2 : 1.4,
                            i == index ? Theme.text : Theme.secondary)
            }
        }
    }

    private func row(label: String, window: ClaudeUsageWindow?, y: CGFloat, right: CGFloat, stale: Bool) {
        let font = Theme.font(9.5, .semibold)
        Draw.line(label, font, Theme.secondary, x: 28, y: y, width: 40)
        let barX: CGFloat = 70
        let tail = window.map { "\(Int($0.percent.rounded()))% · \(ClaudeUsage.countdown(to: $0.resets))" } ?? "–"
        let tailWidth = Draw.width(tail, font) + 2
        let barWidth = max(16, right - barX - tailWidth - 6)
        let bar = NSRect(x: barX, y: y + 4.5, width: barWidth, height: 3.5)
        Draw.roundedRect(bar, radius: 1.75, fill: Theme.track)
        if let window {
            var fill = bar
            fill.size.width = bar.width * CGFloat(min(100, max(0, window.percent)) / 100)
            Draw.roundedRect(fill, radius: 1.75, fill: Self.color(window.percent).withAlphaComponent(stale ? 0.5 : 1))
        }
        Draw.line(tail, font, stale ? Theme.secondary : Theme.text, x: right - tailWidth, y: y, width: tailWidth, align: .right)
    }
}
