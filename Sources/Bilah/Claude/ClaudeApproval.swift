import AppKit

/// Satu permintaan izin Claude Code yang menunggu jawaban dari Touch Bar.
/// Ditulis oleh `Bilah hook` (event PermissionRequest), dibaca Bilah tiap detik.
struct ClaudeApprovalRequest: Codable, Equatable {
    var id: String
    var session: String
    var project: String
    /// Ringkasan tool, mis. "Bash · swift build".
    var detail: String
    /// Sidik tool + input, untuk dibersihkan saat tool itu akhirnya jalan (dijawab di terminal).
    var key: String
    /// Claude menawarkan aturan "jangan tanya lagi" untuk permintaan ini.
    var canAlways: Bool
    /// Isi aturannya, mis. "npm test *".
    var alwaysLabel: String?
    var created: Double
    var deadline: Double
    var hookPID: Int32
    /// Aplikasi tempat sesi berjalan, untuk dibuka saat alert diketuk.
    var appPID: Int32?
    var appBundle: String?
    /// Subagen yang meminta (nil = percakapan utama); subagen paralel punya dialognya sendiri.
    var agent: String?
}

/// Setelan yang dibaca hook (proses terpisah, jadi lewat file, bukan UserDefaults aplikasi).
struct ClaudeApprovalConfig: Codable, Equatable {
    var enabled = true
    /// Berapa lama hook menunggu jawaban dari Touch Bar sebelum menyerahkan ke dialog di terminal.
    var wait: Double = 60
}

enum ClaudeApproval {
    enum Answer: String {
        case allow, always, deny
        /// Lepaskan: hook keluar tanpa keputusan, jawab di terminal saja.
        case skip
    }

    /// Tool yang butuh jawaban berupa input baru (pilihan/rencana), jadi tidak bisa diizinkan dari Touch Bar.
    static let unsupportedTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    static let appBundleID = "local.bilah.app"
    /// Batas waktu hook di settings.json; menunggu jawaban maksimal sedikit di bawahnya.
    static let hookTimeout = 620
    static let waitChoices: [Double] = [30, 60, 120, 300]

    static var directory: URL { ClaudeStore.directory.deletingLastPathComponent().appendingPathComponent("claude-approvals", isDirectory: true) }
    private static var configURL: URL { directory.appendingPathComponent("config.json") }
    private static func requestURL(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }
    private static func answerURL(_ id: String) -> URL { directory.appendingPathComponent(id + ".answer") }

    // MARK: Sisi aplikasi

    static func readConfig() -> ClaudeApprovalConfig {
        (try? Data(contentsOf: configURL)).flatMap { try? JSONDecoder().decode(ClaudeApprovalConfig.self, from: $0) }
            ?? ClaudeApprovalConfig()
    }

    static func writeConfig(_ c: ClaudeApprovalConfig) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(c) else { return }
        try? data.write(to: configURL, options: .atomic)
    }

    /// Permintaan yang masih ditunggu hook-nya. Yang basi (hook sudah mati atau lewat batas) dibersihkan.
    static func pending(now: Double = Date().timeIntervalSince1970) -> [ClaudeApprovalRequest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var out: [ClaudeApprovalRequest] = []
        for f in files where f.pathExtension == "json" && f.lastPathComponent != "config.json" {
            guard let data = try? Data(contentsOf: f),
                  let r = try? JSONDecoder().decode(ClaudeApprovalRequest.self, from: data) else { continue }
            if now > r.deadline + 5 || !processAlive(r.hookPID) {
                remove(r.id)
                continue
            }
            out.append(r)
        }
        return out.sorted { $0.created < $1.created }
    }

    static func answer(_ id: String, _ answer: Answer) {
        try? Data(answer.rawValue.utf8).write(to: answerURL(id), options: .atomic)
    }

    static func remove(_ id: String) {
        try? FileManager.default.removeItem(at: requestURL(id))
        try? FileManager.default.removeItem(at: answerURL(id))
    }

    private static func processAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    // MARK: Sisi hook

    /// Sidik stabil tool + input (FNV-1a), sama untuk PermissionRequest dan PostToolUse dari panggilan yang sama.
    static func key(_ payload: [String: Any]) -> String {
        let tool = payload["tool_name"] as? String ?? ""
        let input = payload["tool_input"].flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        } ?? Data()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in Data(tool.utf8) + [0] + input {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// Tool sudah jalan/gagal atau giliran berakhir: permintaan yang masih menunggu untuk sesi itu sudah dijawab
    /// di terminal. Hapus filenya supaya hook yang menunggu keluar dan alert di Touch Bar hilang.
    static func clear(session: String, key: String?, onlyAgent: String?? = .none, olderThan: Double? = nil) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" && f.lastPathComponent != "config.json" {
            guard let data = try? Data(contentsOf: f),
                  let r = try? JSONDecoder().decode(ClaudeApprovalRequest.self, from: data),
                  r.session == session, key == nil || r.key == key else { continue }
            if case .some(let agent) = onlyAgent, r.agent != agent { continue }
            if let olderThan, r.created > olderThan { continue }
            remove(r.id)
        }
    }

    private static var activeRequest: String?

    /// Event PermissionRequest: tunggu jawaban dari Touch Bar, lalu cetak keputusan untuk Claude Code.
    /// Tanpa jawaban (waktu habis, Bilah tidak jalan, fitur dimatikan): keluar tanpa output, dialog di terminal yang dipakai.
    static func handle(payload: [String: Any], session: ClaudeSession) {
        let tool = payload["tool_name"] as? String ?? ""
        guard !unsupportedTools.contains(tool) else { return }
        let config = readConfig()
        guard config.enabled, isBilahRunning() else { return }

        let suggestion = (payload["permission_suggestions"] as? [[String: Any]])?
            .first { ($0["type"] as? String) == "addRules" && ($0["behavior"] as? String) == "allow"
                && !(($0["rules"] as? [[String: Any]]) ?? []).isEmpty }
        // Label harus mencakup SEMUA aturan yang ikut terkirim saat "Selalu" ditekan.
        let alwaysLabel = suggestion.map { ruleLabel(($0["rules"] as? [[String: Any]]) ?? []) }
        let now = Date().timeIntervalSince1970
        // Claude menampilkan satu dialog izin per sesi: permintaan baru berarti yang lama sudah dijawab
        // (mis. ditolak di terminal, yang tidak memicu event apa pun).
        let agent = payload["agent_id"] as? String
        // Tool paralel bisa minta izin hampir bersamaan: yang dibuat < 2 detik lalu dibiarkan.
        clear(session: session.id, key: nil, onlyAgent: .some(agent), olderThan: now - 2)
        let request = ClaudeApprovalRequest(
            id: UUID().uuidString, session: session.id, project: session.project,
            detail: ClaudeHook.describeTool(payload) ?? tool, key: key(payload),
            canAlways: suggestion != nil, alwaysLabel: alwaysLabel, created: now, deadline: now + config.wait,
            hookPID: getpid(), appPID: session.appPID, appBundle: session.appBundle, agent: agent)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(request),
              (try? data.write(to: requestURL(request.id), options: .atomic)) != nil else { return }

        // Claude Code bisa menghentikan hook (timeout/batal): jangan tinggalkan permintaan yatim.
        activeRequest = request.id
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig) { _ in
                if let id = ClaudeApproval.activeRequest { ClaudeApproval.remove(id) }
                exit(0)
            }
        }
        defer { remove(request.id) }

        var lastAppCheck = Date()
        while Date().timeIntervalSince1970 < request.deadline {
            if let raw = try? String(contentsOf: answerURL(request.id), encoding: .utf8),
               let answer = Answer(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
                if let output = decision(answer, suggestion: suggestion) {
                    FileHandle.standardOutput.write(output)
                }
                return
            }
            // File permintaan dihapus = sudah dijawab di terminal (PostToolUse/Stop membersihkannya).
            guard FileManager.default.fileExists(atPath: requestURL(request.id).path) else { return }
            if Date().timeIntervalSince(lastAppCheck) > 2 {
                guard isBilahRunning() else { return }
                lastAppCheck = Date()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// "npm test:*, rm:*" atau "mcp__x (semua)", maks. dua aturan + "+N".
    static func ruleLabel(_ rules: [[String: Any]]) -> String {
        let names = rules.map { r -> String in
            let tool = r["toolName"] as? String ?? "?"
            if let content = r["ruleContent"] as? String, !content.isEmpty {
                return tool == "Bash" ? content : "\(tool)(\(content))"
            }
            return "\(tool) (semua)"
        }
        let shown = names.prefix(2).joined(separator: ", ")
        return names.count > 2 ? shown + " +\(names.count - 2)" : shown
    }

    private static func isBilahRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID).isEmpty
    }

    static func decision(_ answer: Answer, suggestion: [String: Any]?) -> Data? {
        var decision: [String: Any]
        switch answer {
        case .allow:
            decision = ["behavior": "allow"]
        case .always:
            decision = ["behavior": "allow"]
            if let suggestion { decision["updatedPermissions"] = [suggestion] }
        case .deny:
            decision = ["behavior": "deny", "message": "Ditolak dari Touch Bar (Bilah).", "interrupt": false]
        case .skip:
            return nil
        }
        let output: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        return try? JSONSerialization.data(withJSONObject: output, options: [.withoutEscapingSlashes])
    }
}
