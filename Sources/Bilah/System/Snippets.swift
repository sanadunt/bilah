import AppKit

/// Menempel teks snippet ke aplikasi aktif lewat clipboard + ⌘V, lalu mengembalikan isi clipboard semula.
enum SnippetPaster {
    /// Penanda clipboard sementara (nspasteboard.org): riwayat clipboard Bilah dan pengelola clipboard lain melewatinya.
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static let placeholders = "{tanggal} {jam} {clipboard}"

    /// Ganti {tanggal}/{date}, {jam}/{time}, {clipboard}.
    static func expand(_ text: String, now: Date = Date()) -> String {
        let date = DateFormatter()
        date.dateFormat = "yyyy-MM-dd"
        let time = DateFormatter()
        time.dateFormat = "HH.mm"
        var out = text
        for (keys, value) in [(["{tanggal}", "{date}"], date.string(from: now)), (["{jam}", "{time}"], time.string(from: now))] {
            for k in keys { out = out.replacingOccurrences(of: k, with: value) }
        }
        if out.contains("{clipboard}") {
            // Snippet sebelumnya masih di clipboard: pakai isi clipboard asli pengguna.
            let pb = NSPasteboard.general
            let real = pendingRestore != nil && pb.changeCount == lastWrite
                ? pendingRestore?.first?.string(forType: .string) : pb.string(forType: .string)
            out = out.replacingOccurrences(of: "{clipboard}", with: real ?? "")
        }
        return out
    }

    /// Isi clipboard asli yang menunggu dikembalikan. Snippet yang diketuk beruntun memakai salinan yang sama,
    /// jadi yang dikembalikan tetap clipboard pengguna, bukan teks snippet sebelumnya.
    private static var pendingRestore: [NSPasteboardItem]?
    private static var generation = 0
    /// changeCount tulisan snippet terakhir: kalau clipboard sudah berubah sejak itu, isinya milik pengguna.
    private static var lastWrite = -1

    static func paste(_ text: String, enter: Bool) {
        let pb = NSPasteboard.general
        let reuse = pendingRestore != nil && pb.changeCount == lastWrite
        let saved: [NSPasteboardItem] = (reuse ? pendingRestore : nil) ?? (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        pendingRestore = saved
        generation += 1
        let mine = generation
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: transientType)
        pb.writeObjects([item])
        let ours = pb.changeCount
        lastWrite = ours

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            SystemShortcuts.keyCombo(9, .maskCommand) // ⌘V
            if enter {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { SystemShortcuts.keyCombo(36, []) }
            }
        }
        // Kembalikan clipboard lama, kecuali pengguna sudah menyalin hal lain sementara itu.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            // Ada snippet yang lebih baru: dia yang mengembalikan nanti.
            guard mine == generation else { return }
            pendingRestore = nil
            guard pb.changeCount == ours else { return } // pengguna sudah menyalin hal lain
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }
}

/// Format hasil pemilih warna.
enum ColorFormat: String, CaseIterable, Identifiable {
    case hex, rgb, godot, swiftUI

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hex: "HEX  #4AB3F4"
        case .rgb: "CSS  rgb(74, 179, 244)"
        case .godot: "Godot  Color(\"#4ab3f4\")"
        case .swiftUI: "SwiftUI  Color(red:…)"
        }
    }

    func format(_ color: NSColor) -> String {
        let c = color.usingColorSpace(.sRGB) ?? color
        let r = Int((c.redComponent * 255).rounded()), g = Int((c.greenComponent * 255).rounded()),
            b = Int((c.blueComponent * 255).rounded())
        let hex = String(format: "%02X%02X%02X", r, g, b)
        switch self {
        case .hex: return "#" + hex
        case .rgb: return "rgb(\(r), \(g), \(b))"
        case .godot: return "Color(\"#\(hex.lowercased())\")"
        case .swiftUI:
            func f(_ v: CGFloat) -> String { String(format: "%.3f", v) }
            return "Color(red: \(f(c.redComponent)), green: \(f(c.greenComponent)), blue: \(f(c.blueComponent)))"
        }
    }
}
