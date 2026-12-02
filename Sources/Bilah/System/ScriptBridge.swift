import AppKit

/// Pesan dari skrip ke Touch Bar: `bilah notify` (alert sekali tampil) dan `bilah status` (chip yang menetap
/// di widget Status skrip). Lewat file di ~/Library/Application Support/Bilah, jadi aplikasinya tidak harus
/// sedang jalan saat skrip memanggil.
struct ScriptNotice: Codable, Equatable {
    var title: String
    var detail: String
    var color: String?
    var symbol: String?
    var seconds: Double?
}

struct ScriptStatusEntry: Codable, Equatable {
    var key: String
    var text: String
    var color: String?
    var symbol: String?
    var updated: Double
    /// Hilang sendiri setelah waktu ini (detik epoch).
    var expires: Double?
}

enum ScriptBridge {
    static var root: URL { ClaudeStore.directory.deletingLastPathComponent() }
    static var noticeDirectory: URL { root.appendingPathComponent("notify", isDirectory: true) }
    static var statusURL: URL { root.appendingPathComponent("status.json") }

    static let colors: [String: NSColor] = [
        "hijau": Theme.green, "green": Theme.green, "merah": Theme.red, "red": Theme.red,
        "kuning": Theme.amber, "yellow": Theme.amber, "oranye": Theme.amber, "orange": Theme.amber,
        "biru": Theme.blue, "blue": Theme.blue, "ungu": Theme.violet, "purple": Theme.violet,
        "toska": Theme.teal, "teal": Theme.teal, "abu": Theme.secondary, "gray": Theme.secondary,
    ]

    static func color(_ name: String?) -> NSColor? { name.flatMap { colors[$0.lowercased()] } }

    // MARK: CLI

    static let usage = """
    Pakai:
      bilah notify "Judul" ["detail"] [--warna hijau|merah|kuning|biru|ungu] [--ikon nama.sf.symbol] [--lama 8]
      bilah status <kunci> "teks" [--warna …] [--ikon …] [--lama 10m]
      bilah status <kunci> --hapus
      bilah status --kosongkan

    Contoh:
      godot --export-release "macOS" build/game.dmg && bilah notify "Export selesai" --warna hijau
      bilah status ci "CI hijau" --warna hijau --lama 1j
    """

    /// Pisahkan argumen biasa dan opsi `--nama nilai` / `--bendera`.
    private static func parse(_ args: [String], flags: Set<String>) -> (plain: [String], options: [String: String]) {
        var plain: [String] = []
        var options: [String: String] = [:]
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let name = String(a.dropFirst(2))
                if flags.contains(name) {
                    options[name] = "1"
                } else if i + 1 < args.count {
                    options[name] = args[i + 1]
                    i += 1
                }
            } else {
                plain.append(a)
            }
            i += 1
        }
        return (plain, options)
    }

    /// "90", "90s", "10m" (menit), "2j"/"2h" (jam), "1d" (hari) → detik.
    static func duration(_ s: String?) -> Double? {
        guard let s = s?.lowercased().trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        let units: [Character: Double] = ["s": 1, "d": 86400, "m": 60, "j": 3600, "h": 3600]
        if let last = s.last, let unit = units[last], let n = Double(s.dropLast()) { return n * unit }
        return Double(s)
    }

    static func runNotify(_ args: [String]) -> Int32 {
        let (plain, opt) = parse(args, flags: [])
        guard let title = plain.first, !title.isEmpty else {
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        let notice = ScriptNotice(title: title, detail: plain.dropFirst().joined(separator: " "),
                                  color: opt["warna"] ?? opt["color"], symbol: opt["ikon"] ?? opt["icon"],
                                  seconds: duration(opt["lama"] ?? opt["duration"]))
        try? FileManager.default.createDirectory(at: noticeDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(notice) else { return 1 }
        let name = String(format: "%.3f-%@.json", Date().timeIntervalSince1970, UUID().uuidString)
        return (try? data.write(to: noticeDirectory.appendingPathComponent(name), options: .atomic)) == nil ? 1 : 0
    }

    static func runStatus(_ args: [String]) -> Int32 {
        let (plain, opt) = parse(args, flags: ["hapus", "remove", "kosongkan", "clear"])
        var entries = loadStatus(pruning: false)
        if opt["kosongkan"] != nil || opt["clear"] != nil {
            entries = []
        } else if let key = plain.first {
            entries.removeAll { $0.key == key }
            if opt["hapus"] == nil && opt["remove"] == nil {
                let text = plain.dropFirst().joined(separator: " ")
                guard !text.isEmpty else {
                    FileHandle.standardError.write(Data(usage.utf8))
                    return 2
                }
                let now = Date().timeIntervalSince1970
                entries.append(ScriptStatusEntry(key: key, text: text, color: opt["warna"] ?? opt["color"],
                                                 symbol: opt["ikon"] ?? opt["icon"], updated: now,
                                                 expires: duration(opt["lama"] ?? opt["duration"]).map { now + $0 }))
            }
        } else {
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        return saveStatus(entries) ? 0 : 1
    }

    // MARK: Aplikasi

    /// Ambil dan hapus semua notifikasi yang menunggu (urut waktu kirim).
    static func takeNotices() -> [ScriptNotice] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: noticeDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return files.compactMap { f in
            defer { try? FileManager.default.removeItem(at: f) }
            return (try? Data(contentsOf: f)).flatMap { try? JSONDecoder().decode(ScriptNotice.self, from: $0) }
        }
    }

    static func loadStatus(pruning: Bool = true) -> [ScriptStatusEntry] {
        let list = (try? Data(contentsOf: statusURL)).flatMap { try? JSONDecoder().decode([ScriptStatusEntry].self, from: $0) } ?? []
        let now = Date().timeIntervalSince1970
        return list.filter { $0.expires.map { $0 > now } ?? true }.sorted { $0.updated < $1.updated }
    }

    @discardableResult
    static func saveStatus(_ entries: [ScriptStatusEntry]) -> Bool {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return false }
        return (try? data.write(to: statusURL, options: .atomic)) != nil
    }

    static func removeStatus(_ key: String) {
        saveStatus(loadStatus().filter { $0.key != key })
    }

    // MARK: Perintah `bilah` di terminal

    /// Folder di PATH tempat symlink `bilah` dipasang: Homebrew kalau ada, selain itu ~/.local/bin.
    static var linkDirectory: URL {
        let fm = FileManager.default
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] where fm.isWritableFile(atPath: dir) {
            return URL(fileURLWithPath: dir)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin")
    }

    static var linkURL: URL { linkDirectory.appendingPathComponent("bilah") }

    static var isLinked: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path)) == HookConfig.currentExecutable
    }

    /// Symlink yang menunjuk ke executable Bilah (versi/path mana pun); symlink lain tidak pernah dihapus.
    private static func isBilahLink(_ destination: String) -> Bool {
        destination == HookConfig.currentExecutable || destination.hasSuffix("/Bilah.app/Contents/MacOS/Bilah")
            || destination.hasSuffix("/.build/debug/Bilah") || destination.hasSuffix("/.build/release/Bilah")
    }

    static func installLink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: linkURL.path), isBilahLink(dest) {
            try fm.removeItem(at: linkURL)
        }
        guard (try? fm.attributesOfItem(atPath: linkURL.path)) == nil else {
            throw NSError(domain: "Bilah", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Sudah ada file bernama bilah di \(linkDirectory.path) (bukan milik Bilah)."])
        }
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: HookConfig.currentExecutable)
    }

    static func removeLink() throws {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path), isBilahLink(dest) else { return }
        try FileManager.default.removeItem(at: linkURL)
    }
}

// MARK: - Widget Status skrip

final class ScriptStatusWidget: Widget {
    let kind = WidgetKind.scriptStatus
    private let views = ViewSet<ScriptStatusView>()
    func makeView() -> WidgetView {
        let v = ScriptStatusView()
        v.onTap = { [weak self, weak v] p in
            // Ketuk chip = sudah dibaca, hapus.
            guard let self, let v, let key = v.key(at: p) else { return }
            ScriptBridge.removeStatus(key)
            self.tick()
        }
        views.add(v)
        tick()
        return v
    }

    func tick() {
        let fresh = ScriptBridge.loadStatus()
        views.forEach { $0.entries = fresh }
    }
}

final class ScriptStatusView: WidgetView {
    var entries: [ScriptStatusEntry] = [] { didSet { if entries != oldValue { needsDisplay = true } } }
    private var chips: [(key: String, rect: NSRect)] = []

    override var highlightsWhole: Bool { false }

    init() { super.init(width: 200, minWidth: 120, range: 90...600) }
    required init?(coder: NSCoder) { fatalError() }

    func key(at p: NSPoint) -> String? { chips.first { $0.rect.insetBy(dx: -2, dy: -4).contains(p) }?.key }

    override func drawContent(_ b: NSRect) {
        chips = []
        guard !entries.isEmpty else {
            Draw.symbol("terminal", size: 11, weight: .medium, color: Theme.faint, center: NSPoint(x: 15, y: b.midY))
            Draw.centered("Belum ada status dari skrip", Theme.font(10), Theme.secondary, x: 28, width: b.width - 32,
                          centerY: b.midY)
            return
        }
        let font = Theme.font(10.5, .semibold)
        var x: CGFloat = 4
        // Yang terbaru paling kiri; yang tidak muat dipotong.
        for e in entries.reversed() {
            let tint = ScriptBridge.color(e.color) ?? Theme.secondary
            let hasIcon = e.symbol != nil
            let natural = Draw.width(e.text, font) + (hasIcon ? 32 : 18)
            let w = min(natural, b.width - x - 4)
            guard w >= 40 else { break }
            let r = NSRect(x: x, y: 3, width: w, height: b.height - 6)
            let down = pressPoint.map { r.contains($0) } ?? false
            Draw.roundedRect(r, radius: r.height / 2, fill: tint.withAlphaComponent(down ? 0.45 : 0.22))
            var textX = r.minX + 9
            if let symbol = e.symbol {
                Draw.symbol(symbol, size: 10, weight: .semibold, color: tint, center: NSPoint(x: r.minX + 13, y: r.midY))
                textX = r.minX + 23
            }
            Draw.centered(e.text, font, Theme.text, x: textX, width: r.maxX - textX - 8, centerY: r.midY)
            chips.append((e.key, r))
            x += w + 5
        }
    }
}
