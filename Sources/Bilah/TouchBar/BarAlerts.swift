import AppKit

/// Satu pemberitahuan selebar Touch Bar: izin Claude, kabar dari skrip (`bilah notify`), warna tersalin,
/// pengingat istirahat. Semua lewat satu antrean di DashboardController supaya tidak saling menimpa.
struct BarAlert {
    enum Priority: Int, Comparable {
        case low, normal, high
        static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }
    }

    struct Button {
        var title: String
        var tint: NSColor
        var action: () -> Void
    }

    /// Kunci unik: alert dengan id sama menggantikan yang lama, dan bisa ditarik lewat `withdraw`.
    var id: String
    var symbol: String
    var tint: NSColor
    var title: String
    var detail: String
    var buttons: [Button] = []
    var priority: Priority = .normal
    /// Tutup sendiri setelah sekian detik; nil = tetap sampai dijawab, ditutup, atau ditarik.
    var timeout: TimeInterval? = 8
    /// Kotak warna sebagai pengganti ikon (pemilih warna).
    var swatch: NSColor?
    /// Ketuk badan alert. Tanpa ini, ketuk = tutup.
    var onTap: (() -> Void)?
    /// Ditutup tanpa memilih tombol (× atau habis waktu).
    var onDismiss: (() -> Void)?
}

/// Tampilan alert: ikon, judul + detail, lalu tombol-tombol di kanan.
final class AlertView: WidgetView {
    enum Hit: Equatable { case body, button(Int) }

    private let alert: BarAlert
    private static let buttonGap: CGFloat = 6

    var onHit: ((Hit) -> Void)?

    override var highlightsWhole: Bool { false }

    init(alert: BarAlert, width: CGFloat) {
        self.alert = alert
        super.init(width: width)
        onTap = { [weak self] p in
            guard let self else { return }
            self.onHit?(self.hit(p))
        }
        // Alert yang menunggu jawaban (tanpa batas waktu) berdenyut pelan supaya terlihat.
        animating = alert.timeout == nil
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func buttonWidth(_ title: String) -> CGFloat {
        max(58, Draw.width(title, Theme.font(11, .semibold)) + 26)
    }

    private var buttonRects: [NSRect] {
        var x = bounds.width - 4
        var rects: [NSRect] = []
        for b in alert.buttons.reversed() {
            let w = Self.buttonWidth(b.title)
            x -= w
            rects.insert(NSRect(x: x, y: 3, width: w, height: bounds.height - 6), at: 0)
            x -= Self.buttonGap
        }
        return rects
    }

    func hit(_ p: NSPoint) -> Hit {
        for (i, r) in buttonRects.enumerated() where r.insetBy(dx: -Self.buttonGap / 2, dy: -3).contains(p) {
            return .button(i)
        }
        return .body
    }

    override func drawContent(_ b: NSRect) {
        let phase = alert.timeout == nil ? CGFloat((sin(Animator.now * 3) + 1) / 2) : 0
        Draw.roundedRect(b, radius: Theme.radius, fill: alert.tint.withAlphaComponent(0.16 + 0.08 * phase))

        let pressed = pressPoint.map(hit)
        let rects = buttonRects
        let textRight = (rects.first?.minX ?? b.width) - 8
        if pressed == .body {
            Draw.roundedRect(NSRect(x: 0, y: 0, width: textRight + 4, height: b.height), radius: Theme.radius,
                             fill: Theme.pillPressed.withAlphaComponent(0.6))
        }

        let iconCenter = NSPoint(x: 19, y: b.midY)
        if let swatch = alert.swatch {
            let r = NSRect(x: iconCenter.x - 9, y: iconCenter.y - 9, width: 18, height: 18)
            Draw.roundedRect(r.insetBy(dx: -1, dy: -1), radius: 5, fill: Theme.text.withAlphaComponent(0.6))
            Draw.roundedRect(r, radius: 4, fill: swatch)
        } else {
            Draw.symbol(alert.symbol, size: 13.5, weight: .semibold, color: alert.tint, center: iconCenter)
        }

        let textX: CGFloat = 36
        let width = max(20, textRight - textX)
        if alert.detail.isEmpty {
            Draw.centered(alert.title, Theme.font(11.5, .bold), Theme.text, x: textX, width: width, centerY: b.midY)
        } else {
            Draw.line(alert.title, Theme.font(11, .bold), Theme.text, x: textX, y: 3, width: width)
            Draw.line(alert.detail, Theme.font(9.5), Theme.secondary, x: textX, y: 16, width: width)
        }

        for (i, (button, r)) in zip(alert.buttons, rects).enumerated() {
            let down = pressed == .button(i)
            Draw.roundedRect(r, radius: r.height / 2, fill: button.tint.withAlphaComponent(down ? 0.55 : 0.3))
            Draw.centered(button.title, Theme.font(11, .semibold), Theme.text, x: r.minX, width: r.width,
                          centerY: r.midY, align: .center)
        }
    }
}
