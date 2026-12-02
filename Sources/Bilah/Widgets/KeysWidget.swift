import AppKit
import Carbon

// MARK: - Model

/// Satu kombinasi tombol: kode tombol (virtual key) + modifier (⌘ ⇧ ⌥ ⌃).
struct KeyStroke: Codable, Hashable {
    var keyCode: UInt16
    var command = false
    var shift = false
    var option = false
    var control = false

    var flags: CGEventFlags {
        var f: CGEventFlags = []
        if command { f.insert(.maskCommand) }
        if shift { f.insert(.maskShift) }
        if option { f.insert(.maskAlternate) }
        if control { f.insert(.maskControl) }
        // Tombol F, panah, dan sejenisnya di keyboard asli selalu membawa flag fn.
        if KeyNames.isFunctionRow(keyCode) { f.insert(.maskSecondaryFn) }
        return f
    }

    var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + KeyNames.name(keyCode)
    }

    init(keyCode: UInt16, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.keyCode = keyCode
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    init(event: NSEvent) {
        let m = event.modifierFlags
        self.init(keyCode: event.keyCode, command: m.contains(.command), shift: m.contains(.shift),
                  option: m.contains(.option), control: m.contains(.control))
    }
}

struct KeyButton: Codable, Hashable, Identifiable {
    var id = UUID()
    /// Label di Touch Bar; kosong = tampilkan kombinasinya (mis. ⌘B).
    var title: String
    var stroke: KeyStroke

    var label: String { title.trimmingCharacters(in: .whitespaces).isEmpty ? stroke.display : title }
}

/// Sekumpulan tombol. Set dengan daftar aplikasi otomatis dipakai saat aplikasi itu aktif.
struct KeySet: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var keys: [KeyButton]
    /// Bundle id aplikasi yang memakai set ini otomatis.
    var apps: [String] = []

    static func f(_ n: Int) -> KeyButton {
        KeyButton(title: "F\(n)", stroke: KeyStroke(keyCode: KeyNames.fKeys[n - 1]))
    }

    static var functionKeys: KeySet {
        KeySet(name: "F1–F12", keys: [KeyButton(title: "esc", stroke: KeyStroke(keyCode: 53))] + (1...12).map(f))
    }

    /// Pintasan editor Godot 4 di macOS (docs: Play ⌘B, Play Scene ⌘R, Pause ⌘⌃Y, Stop ⌘.).
    static var godot: KeySet {
        KeySet(name: "Godot", keys: [
            KeyButton(title: "▶ Main", stroke: KeyStroke(keyCode: 11, command: true)),
            KeyButton(title: "Scene", stroke: KeyStroke(keyCode: 15, command: true)),
            KeyButton(title: "Jeda", stroke: KeyStroke(keyCode: 16, command: true, control: true)),
            KeyButton(title: "■ Stop", stroke: KeyStroke(keyCode: 47, command: true)),
            KeyButton(title: "Simpan", stroke: KeyStroke(keyCode: 1, command: true)),
        ], apps: ["org.godotengine.godot"])
    }

    static var xcode: KeySet {
        KeySet(name: "Xcode", keys: [
            KeyButton(title: "Build", stroke: KeyStroke(keyCode: 11, command: true)),
            KeyButton(title: "▶ Run", stroke: KeyStroke(keyCode: 15, command: true)),
            KeyButton(title: "■ Stop", stroke: KeyStroke(keyCode: 47, command: true)),
            KeyButton(title: "Test", stroke: KeyStroke(keyCode: 32, command: true)),
            KeyButton(title: "Clean", stroke: KeyStroke(keyCode: 40, command: true, shift: true)),
        ], apps: ["com.apple.dt.Xcode"])
    }

    static var defaults: [KeySet] { [functionKeys, godot, xcode] }
}

// MARK: - Nama tombol

enum KeyNames {
    static let fKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    static let special: [UInt16: String] = [
        53: "esc", 36: "↩", 76: "⌤", 48: "⇥", 49: "Spasi", 51: "⌫", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
    ]

    /// Tombol khusus yang bisa dipilih dari menu (tidak bisa direkam karena Touch Bar menggantikan baris F).
    static var pickable: [(name: String, code: UInt16)] {
        [("esc", 53)] + fKeys.enumerated().map { ("F\($0.offset + 1)", $0.element) }
            + [("↩ Return", 36), ("⇥ Tab", 48), ("Spasi", 49), ("⌫ Delete", 51), ("⌦ Hapus maju", 117),
               ("← Kiri", 123), ("→ Kanan", 124), ("↑ Atas", 126), ("↓ Bawah", 125),
               ("Home", 115), ("End", 119), ("Page Up", 116), ("Page Down", 121)]
    }

    static func isFunctionRow(_ code: UInt16) -> Bool {
        fKeys.contains(code) || [115, 119, 116, 121, 117, 123, 124, 125, 126].contains(code)
    }

    static func name(_ code: UInt16) -> String {
        if let i = fKeys.firstIndex(of: code) { return "F\(i + 1)" }
        if let s = special[code] { return s }
        return translate(code)?.uppercased() ?? "#\(code)"
    }

    /// Huruf untuk kode tombol menurut layout keyboard yang aktif.
    private static func translate(_ code: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf -> String? in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let s = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
    }
}

// MARK: - Widget

final class KeysWidget: Widget {
    let kind = WidgetKind.keys
    private let settings: SettingsStore
    private let views = ViewSet<KeysView>()
    private var frontmost: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    private var observer: NSObjectProtocol?

    init(settings: SettingsStore) {
        self.settings = settings
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let self, let id = app?.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
            self.frontmost = id
            self.push()
        }
    }

    /// Set untuk aplikasi yang aktif; kalau tidak ada yang cocok, set bawaan.
    var currentSet: KeySet? {
        if settings.keysFollowApp, let app = frontmost,
           let match = settings.keySets.first(where: { $0.apps.contains(app) && !$0.keys.isEmpty }) {
            return match
        }
        return settings.fallbackKeySet
    }

    func makeView() -> WidgetView {
        let v = KeysView(defaultCount: settings.fallbackKeySet?.keys.count ?? 6)
        v.onTap = { [weak v] p in
            guard let v, let key = v.key(at: p) else { return }
            guard SystemActions.hasAccessibility else {
                SystemActions.requestAccessibility()
                v.flash()
                return
            }
            SystemShortcuts.keyCombo(CGKeyCode(key.stroke.keyCode), key.stroke.flags)
        }
        views.add(v)
        push()
        return v
    }

    func tick() { push() }

    private func push() {
        let set = currentSet
        views.forEach { $0.keySet = set }
    }
}

final class KeysView: WidgetView {
    var keySet: KeySet? { didSet { if keySet != oldValue { needsDisplay = true } } }
    private var flashUntil = Date.distantPast

    override var highlightsWhole: Bool { false }

    init(defaultCount: Int) {
        let width = CGFloat(max(3, defaultCount)) * 34 + 6
        super.init(width: width, minWidth: min(width, 120), range: 90...1000)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var keys: [KeyButton] { keySet?.keys ?? [] }

    private func rect(_ i: Int) -> NSRect {
        let n = CGFloat(max(1, keys.count))
        let w = (bounds.width - 6) / n
        return NSRect(x: 3 + w * CGFloat(i), y: 3, width: w, height: bounds.height - 6)
    }

    func key(at p: NSPoint) -> KeyButton? {
        keys.indices.first { rect($0).insetBy(dx: -1, dy: -3).contains(p) }.map { keys[$0] }
    }

    func flash() {
        flashUntil = Date() + 2
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.1) { [weak self] in self?.needsDisplay = true }
    }

    override func drawContent(_ b: NSRect) {
        guard !keys.isEmpty else {
            Draw.symbol("keyboard", size: 11, weight: .medium, color: Theme.faint, center: NSPoint(x: 15, y: b.midY))
            Draw.centered("Atur tombol di jendela Bilah", Theme.font(10), Theme.secondary, x: 28, width: b.width - 32,
                          centerY: b.midY)
            return
        }
        let pressed = pressPoint.flatMap(key(at:))
        let warn = flashUntil > Date()
        for (i, key) in keys.enumerated() {
            let r = rect(i).insetBy(dx: 1.5, dy: 0)
            let down = pressed?.id == key.id
            Draw.roundedRect(r, radius: 5, fill: down ? Theme.pillPressed : NSColor(white: 1, alpha: 0.07))
            let size: CGFloat = r.width < 34 ? 9.5 : 10.5
            Draw.centered(key.label, Theme.font(size, .semibold), warn ? Theme.amber : Theme.text,
                          x: r.minX + 2, width: r.width - 4, centerY: r.midY, align: .center)
        }
    }
}
