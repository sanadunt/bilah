import Foundation

/// Branch + jumlah file berubah untuk folder sesi Claude, dibaca di latar dan di-cache.
final class GitInfo {
    struct Status: Equatable {
        var branch: String
        var changed: Int
        var ahead: Int

        /// "main ●3 ↑2"
        var short: String {
            branch + (changed > 0 ? " ●\(changed)" : "") + (ahead > 0 ? " ↑\(ahead)" : "")
        }
    }

    static let shared = GitInfo()

    private var cache: [String: (status: Status?, at: Date)] = [:]
    private var loading: Set<String> = []
    private let queue = DispatchQueue(label: "bilah.git", qos: .utility)

    /// Git dari Command Line Tools/Xcode/Homebrew. /usr/bin/git sengaja tidak dipakai: tanpa CLT ia memunculkan
    /// dialog instalasi.
    static let executable: String? = [
        "/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    /// Status terakhir yang diketahui (bisa nil); minta baca ulang di latar kalau sudah > 10 detik.
    func status(for dir: String, changed: @escaping () -> Void) -> Status? {
        let cached = cache[dir]
        // Bukan repo atau git terlalu lambat (dihentikan setelah 3 dtk): jangan dicoba tiap 10 detik.
        let maxAge: TimeInterval = cached?.status == nil ? 120 : 10
        if (cached.map { Date().timeIntervalSince($0.at) > maxAge } ?? true), !loading.contains(dir), let git = Self.executable {
            loading.insert(dir)
            queue.async { [weak self] in
                let status = Self.read(dir, git: git)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.loading.remove(dir)
                    let old = self.cache[dir]?.status
                    // Gagal sekali (git lambat, rebase setengah jalan) pada repo yang sudah dikenal: pertahankan
                    // branch lama dan coba lagi 10 detik kemudian. Backoff 2 menit hanya untuk folder yang memang bukan repo.
                    self.cache[dir] = (status ?? old, Date())
                    if old != status { changed() }
                }
            }
        }
        return cached?.status
    }

    static func read(_ dir: String, git: String) -> Status? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["--no-optional-locks", "-C", dir, "status", "--porcelain=v2", "--branch", "--untracked-files=normal"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // Repo raksasa jangan sampai menggantung: batasi 3 detik.
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> Status? {
        var branch: String?
        var ahead = 0
        var changed = 0
        for line in text.split(separator: "\n") {
            if line.hasPrefix("# branch.head ") {
                let head = String(line.dropFirst("# branch.head ".count))
                branch = head == "(detached)" ? "detached" : head
            } else if line.hasPrefix("# branch.ab ") {
                let parts = line.split(separator: " ")
                if parts.count >= 3 { ahead = Int(parts[2].dropFirst()) ?? 0 }
            } else if !line.hasPrefix("#") {
                changed += 1
            }
        }
        return branch.map { Status(branch: $0, changed: changed, ahead: ahead) }
    }
}
