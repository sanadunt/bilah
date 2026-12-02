import AppKit
import SwiftUI

// MARK: Tombol keyboard

struct KeysPage: View {
    @ObservedObject var store: SettingsStore
    @State private var selected: UUID?

    /// Set yang sedang diedit (selalu dicari lewat id, bukan index, supaya aman saat set dihapus).
    private var editingID: UUID? {
        let id = selected ?? store.defaultKeySet
        return store.keySets.contains { $0.id == id } ? id : store.keySets.first?.id
    }

    private func setBinding(_ id: UUID) -> Binding<KeySet> {
        Binding(get: { store.keySets.first { $0.id == id } ?? KeySet(id: id, name: "", keys: []) },
                set: { new in
                    guard let i = store.keySets.firstIndex(where: { $0.id == id }) else { return }
                    store.keySets[i] = new
                })
    }

    private func updateKey(set: UUID, key: UUID, _ change: (inout KeyButton) -> Void) {
        guard let s = store.keySets.firstIndex(where: { $0.id == set }),
              let k = store.keySets[s].keys.firstIndex(where: { $0.id == key }) else { return }
        change(&store.keySets[s].keys[k])
    }

    var body: some View {
        PageScaffold(title: "Tombol keyboard",
                     subtitle: "Touch Bar Bilah menutupi baris F1–F12 dan Esc. Widget ini mengembalikannya, plus tombol pintasan apa pun (⌘B, ⌘R…). Set ikut berganti sesuai aplikasi yang aktif, mis. Godot atau Xcode.") {
            Form {
                Section {
                    Picker("Set bawaan", selection: $store.defaultKeySet) {
                        ForEach(store.keySets) { Text($0.name).tag($0.id) }
                    }
                    Toggle("Ganti set otomatis sesuai aplikasi yang aktif", isOn: $store.keysFollowApp)
                    HStack {
                        Picker("Edit set", selection: Binding(get: { editingID }, set: { selected = $0 })) {
                            ForEach(store.keySets) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Menu("Tambah set") {
                            Button("Kosong") { add(KeySet(name: "Set baru", keys: [])) }
                            Divider()
                            Button("F1–F12 + Esc") { add(.functionKeys) }
                            Button("Godot") { add(.godot) }
                            Button("Xcode") { add(.xcode) }
                        }
                        .fixedSize()
                    }
                } footer: {
                    Text("Widget Tombol keyboard belum tampil? Nyalakan di Tata letak. Butuh izin Aksesibilitas untuk mengirim tombol.")
                        .foregroundStyle(.secondary)
                }

                if let id = editingID {
                    let set = setBinding(id)
                    Section("Set “\(set.wrappedValue.name)”") {
                        TextField("Nama set", text: set.name)
                        AppsRow(apps: set.apps)
                        Button("Hapus set ini", role: .destructive) { remove(id) }
                            .disabled(store.keySets.count <= 1)
                    }
                    Section {
                        ForEach(set.wrappedValue.keys) { key in
                            KeyRow(key: key,
                                   onTitle: { title in updateKey(set: id, key: key.id) { $0.title = title } },
                                   onStroke: { stroke in updateKey(set: id, key: key.id) { $0.stroke = stroke } },
                                   onDelete: { set.wrappedValue.keys.removeAll { $0.id == key.id } })
                                .id(key.id)
                        }
                        .onMove { set.wrappedValue.keys.move(fromOffsets: $0, toOffset: $1) }
                        Button {
                            set.wrappedValue.keys.append(KeyButton(title: "", stroke: KeyStroke(keyCode: 53)))
                        } label: {
                            Label("Tambah tombol", systemImage: "plus")
                        }
                    } header: {
                        Text("Tombol")
                    } footer: {
                        Text("Klik Rekam lalu tekan kombinasinya di keyboard. Tombol F dan Esc dipilih lewat menu, karena baris F fisik sedang dipakai Touch Bar. Label boleh kosong: yang tampil kombinasinya.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func add(_ set: KeySet) {
        var s = set
        s.id = UUID()
        s.keys = s.keys.map { var k = $0; k.id = UUID(); return k }
        store.keySets.append(s)
        selected = s.id
    }

    private func remove(_ id: UUID) {
        guard store.keySets.count > 1 else { return }
        store.keySets.removeAll { $0.id == id }
        if store.defaultKeySet == id { store.defaultKeySet = store.keySets[0].id }
        selected = store.keySets[0].id
    }
}

/// Aplikasi yang otomatis memakai set ini.
private struct AppsRow: View {
    @Binding var apps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Otomatis untuk aplikasi").font(.callout)
            if apps.isEmpty {
                Text("Belum ada: set ini hanya dipakai kalau dipilih sebagai set bawaan.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(apps, id: \.self) { id in
                HStack(spacing: 8) {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                        Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                    } else {
                        Text(id).font(.system(.body, design: .monospaced))
                    }
                    Spacer(minLength: 0)
                    Button { apps.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Button("Tambah aplikasi…", action: pick)
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier, !apps.contains(id) { apps.append(id) }
        }
    }
}

private struct KeyRow: View {
    let key: KeyButton
    let onTitle: (String) -> Void
    /// Dipanggil lewat id tombol (bukan binding ber-index), jadi aman walau baris lain dihapus saat merekam.
    let onStroke: (KeyStroke) -> Void
    let onDelete: () -> Void
    @State private var recording = false
    @State private var monitor: Any?

    private func toggled(_ change: (inout KeyStroke) -> Void) {
        var s = key.stroke
        change(&s)
        onStroke(s)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            TextField("Label", text: Binding(get: { key.title }, set: onTitle), prompt: Text("Label (opsional)"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 70, idealWidth: 130, maxWidth: 170)
            Text(recording ? "Tekan tombol…" : key.stroke.display)
                .font(.system(.body, design: .rounded).weight(.semibold))
                .foregroundStyle(recording ? Color.orange : Color.primary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)))
            Spacer(minLength: 4)
            Button(recording ? "Batal" : "Rekam") { recording ? stop() : start() }
            Menu {
                ForEach(KeyNames.pickable, id: \.code) { item in
                    Button(item.name) { toggled { $0.keyCode = item.code } }
                }
            } label: {
                Image(systemName: "keyboard")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Pilih tombol khusus (F1–F12, Esc, panah…)")
            modifier("⌃", key.stroke.control) { toggled { $0.control.toggle() } }
            modifier("⌥", key.stroke.option) { toggled { $0.option.toggle() } }
            modifier("⇧", key.stroke.shift) { toggled { $0.shift.toggle() } }
            modifier("⌘", key.stroke.command) { toggled { $0.command.toggle() } }
            Button {
                stop()
                onDelete()
            } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
        .onDisappear(perform: stop)
    }

    private func modifier(_ symbol: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(symbol, action: action)
            .buttonStyle(.borderless)
            .font(.system(size: 13, weight: on ? .bold : .regular))
            .foregroundStyle(on ? Color.accentColor : Color.secondary)
            .frame(width: 18)
    }

    private func start() {
        stop()
        recording = true
        let record = onStroke
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            record(KeyStroke(event: event))
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

// MARK: Snippet

struct SnippetDraft: Identifiable {
    let id = UUID()
    var name = ""
    var text = ""
    var enter = false
}

struct SnippetSheet: View {
    @State var draft: SnippetDraft
    let onSave: (SnippetDraft) -> Void
    let onCancel: () -> Void

    private static let presets: [(String, String, Bool)] = [
        ("lanjut", "lanjut", true),
        ("/compact", "/compact", true),
        ("commit & push", "commit dan push perubahannya", true),
        ("Salam", "Assalamualaikum, ", false),
        ("Tanggal", "{tanggal}", false),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Snippet").font(.title3.weight(.semibold))
                Spacer()
                Menu("Contoh") {
                    ForEach(Self.presets, id: \.0) { p in
                        Button(p.0) {
                            draft.name = p.0
                            draft.text = p.1
                            draft.enter = p.2
                        }
                    }
                }
                .fixedSize()
            }
            Text("Ketuk tombolnya di Touch Bar: teks ini langsung tertempel di aplikasi yang aktif (clipboard-mu dikembalikan seperti semula). Bisa pakai \(SnippetPaster.placeholders).")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Nama tombol, mis. lanjut", text: $draft.name)
            TextEditor(text: $draft.text)
                .font(.system(.body, design: .monospaced))
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            Toggle("Tekan Return setelah ditempel (kirim prompt ke Claude)", isOn: $draft.enter)
            HStack {
                Spacer()
                Button("Batal", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Tambah") { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty || draft.text.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: Skrip & status

struct ScriptsPage: View {
    @State private var linked = ScriptBridge.isLinked
    @State private var entries = ScriptBridge.loadStatus()
    @State private var message: String?
    @State private var copied: String?
    private let ticker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private static let examples = [
        "bilah notify \"Export selesai\" --warna hijau",
        "swift build && bilah notify \"Build OK\" --warna hijau || bilah notify \"Build gagal\" --warna merah",
        "bilah status ci \"CI hijau\" --warna hijau --ikon checkmark.seal.fill --lama 1j",
        "bilah status ci --hapus",
    ]

    var body: some View {
        PageScaffold(title: "Skrip & status",
                     subtitle: "Skrip, build, export Godot, atau CI bisa mengirim kabar ke Touch Bar. bilah notify muncul sekali sebagai pemberitahuan; bilah status menetap di widget Status skrip sampai diketuk atau kedaluwarsa.") {
            Form {
                Section {
                    HStack {
                        Image(systemName: linked ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(linked ? .green : .secondary)
                        Text(linked ? "Perintah bilah siap di \(ScriptBridge.linkURL.path)" : "Perintah bilah belum dipasang")
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Button(linked ? "Copot" : "Pasang") {
                            do {
                                if linked { try ScriptBridge.removeLink() } else { try ScriptBridge.installLink() }
                                message = nil
                            } catch {
                                message = "Gagal: \(error.localizedDescription)"
                            }
                            linked = ScriptBridge.isLinked
                        }
                    }
                    if ScriptBridge.linkDirectory.path.hasSuffix(".local/bin") {
                        Text(verbatim: "Pastikan ~/.local/bin ada di PATH, mis. tambahkan export PATH=\"$HOME/.local/bin:$PATH\" di ~/.zshrc.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("Perintah terminal")
                } footer: {
                    Text("Tanpa dipasang pun bisa: panggil langsung \(HookConfig.currentExecutable)")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Section("Contoh") {
                    ForEach(Self.examples, id: \.self) { line in
                        HStack(alignment: .top) {
                            Text(line).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button(copied == line ? "✓" : "Salin") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(line, forType: .string)
                                copied = line
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button("Kirim notifikasi uji ke Touch Bar") {
                        _ = ScriptBridge.runNotify(["Halo dari Bilah 👋", "Ini contoh bilah notify", "--warna", "biru"])
                    }
                }

                Section {
                    if entries.isEmpty {
                        Text("Belum ada status.").foregroundStyle(.secondary)
                    }
                    ForEach(entries, id: \.key) { e in
                        HStack {
                            Circle().fill(Color(nsColor: ScriptBridge.color(e.color) ?? Theme.secondary)).frame(width: 8, height: 8)
                            Text(e.key).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                            Text(e.text).lineLimit(1)
                            Spacer(minLength: 8)
                            Button { ScriptBridge.removeStatus(e.key); entries = ScriptBridge.loadStatus() } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if !entries.isEmpty {
                        Button("Kosongkan semua") { ScriptBridge.saveStatus([]); entries = [] }
                    }
                } header: {
                    Text("Status sekarang")
                } footer: {
                    Text("Nyalakan widget Status skrip di Tata letak untuk melihatnya di Touch Bar.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .onReceive(ticker) { _ in
            entries = ScriptBridge.loadStatus()
            linked = ScriptBridge.isLinked
        }
    }
}
