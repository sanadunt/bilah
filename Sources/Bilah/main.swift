import AppKit

let arguments = CommandLine.arguments
if arguments.count > 1 {
    switch arguments[1] {
    case "hook":
        ClaudeHook.run()
        exit(0)
    case "statusline":
        exit(ClaudeUsage.runStatusLine(Array(arguments.dropFirst(2))))
    case "notify":
        exit(ScriptBridge.runNotify(Array(arguments.dropFirst(2))))
    case "status":
        exit(ScriptBridge.runStatus(Array(arguments.dropFirst(2))))
    case "help", "--help", "-h":
        print(ScriptBridge.usage)
        exit(0)
    case "hook-config":
        print(HookConfig.json(executable: Bundle.main.executablePath ?? arguments[0]))
        exit(0)
    case "config-test":
        Snapshot.configTest(URL(fileURLWithPath: arguments[2]))
        exit(0)
    case "edit-bench":
        Snapshot.editBench()
    case "layout-check":
        exit(Snapshot.layoutCheck() ? 0 : 1)
    case "music-status":
        // Diagnosis: apa yang terbaca sebagai Now Playing, dan lewat jalur mana.
        let monitor = MusicMonitor()
        monitor.start()
        RunLoop.main.run(until: Date().addingTimeInterval(5))
        let i = monitor.info
        print("jalur:", monitor.universal ? "universal (MediaRemote)" : "cadangan (AppleScript)")
        print("app:", i?.bundleID ?? "-", "| judul:", i?.title ?? "-", "| diputar:", i?.playing ?? false,
              "| posisi:", Int(i?.currentPosition ?? 0), "/", Int(i?.duration ?? 0))
        monitor.stop()
        exit(0)
    case "snapshot-window":
        let pageArg = arguments.count > 3 ? arguments[3] : "widgets"
        Snapshot.window(path: arguments.count > 2 ? arguments[2] : "bilah-window.png",
                        page: Page(rawValue: pageArg) ?? .layout, editing: pageArg == "edit")
        exit(0)
    case "snapshot":
        Snapshot.run(path: arguments.count > 2 ? arguments[2] : "bilah-preview.png")
        exit(0)
    default:
        // Perintah salah ketik lewat terminal (mis. `bilah notif`): jangan malah membuka Bilah kedua.
        if !arguments[1].hasPrefix("-") {
            FileHandle.standardError.write(Data(("Perintah tidak dikenal: \(arguments[1])\n\n" + ScriptBridge.usage + "\n").utf8))
            exit(2)
        }
    }
} else if (arguments[0] as NSString).lastPathComponent == "bilah" {
    // `bilah` tanpa argumen dari terminal (symlink): tampilkan bantuan, jangan buka aplikasinya.
    print(ScriptBridge.usage)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
