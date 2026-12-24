import Foundation

/// Ujian 1.5: sesi Claude dan Codex, fail sementara, build output, Docker dan amaran.
/// Semuanya dalam folder home palsu; data sebenar tak disentuh.
enum AISelfTest {
    static func run() {
        var ok = true
        func check(_ l: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + l); if !c { ok = false } }
        let fm = FileManager.default
        let root = "/private" + NSTemporaryDirectory().replacingOccurrences(of: "/private", with: "") + "sapu-aitest-" + UUID().uuidString
        let realDefaults = Prefs.defaults
        let suite = "app.sapu.test." + UUID().uuidString
        Prefs.defaults = UserDefaults(suiteName: suite)!
        AppSupport.override = root + "/support"
        SizeCache.reset()
        defer {
            Prefs.defaults.removePersistentDomain(forName: suite); Prefs.defaults = realDefaults
            AppSupport.override = nil; SizeCache.reset(); try? fm.removeItem(atPath: root)
        }
        let home = root + "/home"
        func age(_ p: String, _ days: Double) { try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86400)], ofItemAtPath: p) }
        func file(_ p: String, mb: Double = 2, days: Double = 0) {
            try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: p, contents: Data(repeating: 7, count: Int(mb * 1_048_576))); age(p, days)
        }
        func uid() -> String { UUID().uuidString.lowercased() }

        // --- sesi Claude
        let proj = home + "/.claude/projects/" + home.replacingOccurrences(of: "/", with: "-") + "-kedai"
        let wt = proj + "--claude-worktrees-abc-123"
        let old60 = uid(), old10 = uid(), live = uid(), fresh = uid(), old200 = uid(), reopened = uid()
        file(proj + "/\(old60).jsonl", mb: 60, days: 60)
        file(proj + "/\(old60)/subagents/a.jsonl", days: 60)
        age(proj + "/\(old60)/subagents", 60); age(proj + "/\(old60)", 60)
        file(wt + "/\(reopened).jsonl", days: 60)
        file(proj + "/\(old10).jsonl", days: 10)
        file(proj + "/\(live).jsonl", days: 60)
        file(proj + "/\(fresh).jsonl", days: 0)
        file(wt + "/\(old200).jsonl", days: 200)
        file(proj + "/memory/MEMORY.md", mb: 5, days: 300)
        file(home + "/.claude/sessions/1.json", mb: 0)
        try? #"{"pid":\#(getpid()),"sessionId":"\#(live)"}"#.write(toFile: home + "/.claude/sessions/1.json", atomically: true, encoding: .utf8)
        try? #"{"pid":999999,"sessionId":"\#(old60)"}"#.write(toFile: home + "/.claude/sessions/2.json", atomically: true, encoding: .utf8)
        // --- Codex
        let cx = home + "/.codex/sessions/2026/01/02/rollout-2026-01-02T00-00-00-\(uid()).jsonl.zst"
        let cxOpen = home + "/.codex/sessions/2026/01/02/rollout-2026-01-02T00-00-01-\(uid()).jsonl"
        file(cx, days: 100); file(cxOpen, days: 100)
        file(home + "/.codex/thread_history_1.sqlite", mb: 210, days: 100)
        file(home + "/.codex/auth.json", mb: 0, days: 100)
        // --- fail sementara
        let tmp = root + "/tmp-claude"
        file(tmp + "/s/111/scratchpad/a.bin", mb: 6, days: 20)
        file(tmp + "/s/222/repo/a.bin", mb: 6, days: 20); file(tmp + "/s/222/repo/.git/HEAD", mb: 0, days: 20)
        file(tmp + "/s/333/a.bin", mb: 6, days: 0)
        for d in ["/s/111/scratchpad", "/s/111", "/s/222/repo/.git", "/s/222/repo", "/s/222"] { age(tmp + d, 20) }

        var use = LiveUse.read(home: home)
        check("aktif: proses hidup dikesan, proses mati tidak", use.known && use.ids.contains(live) && !use.ids.contains(old60))
        use.open.append(cxOpen)
        let items = AITools.scan(home: home, tmp: tmp, live: use)
        var offered = Set<String>()
        for i in items where i.safety != .locked {
            if case .idle(let p, _) = i.action { offered.formUnion(p) } else { offered.insert(i.path) }
        }
        check("sesi lama ditawarkan bersama folder subagent", offered.contains(proj + "/\(old60).jsonl") && offered.contains(proj + "/\(old60)"))
        check("sesi hidup, sesi hari ini dan memori tak ditawarkan", !offered.contains { $0.contains(live) || $0.contains(fresh) || $0.contains("memory") })
        check("Codex: sesi lama ditawarkan, yang sedang dibuka tidak", offered.contains(cx) && !offered.contains(cxOpen))
        check("Codex: pangkalan data dikunci, auth tak disenaraikan", items.contains { $0.path.hasSuffix(".sqlite") && $0.safety == .locked } && !items.contains { $0.path.contains("auth") })
        check("sesi: tiada yang dipilih secara automatik", !items.contains { $0.selected && ($0.kind ?? "").hasPrefix("Sesi") })
        let enriched = ItemMeta.enrich(items)
        let cutoff = Date().addingTimeInterval(-90 * 86400)
        let over90 = enriched.filter { ($0.kind ?? "").hasPrefix("Sesi ") && $0.safety != .locked && ($0.lastUsed ?? Date()) < cutoff }
        var p90 = [String]()
        for i in over90 { if case .idle(let p, _) = i.action { p90 += p } }
        check("pilih > 90 hari: hanya sesi 100 dan 200 hari", Set(p90) == [cx, wt + "/\(old200).jsonl"])
        func tempItem(_ s: String) -> CleanItem? { items.first { $0.name.hasPrefix("Fail sementara") && $0.name.contains(s) } }
        check("sementara: lama selamat, ada git perlu semak, hari ini dikunci",
              tempItem("lebih 7")?.safety == .safe && tempItem("git")?.safety == .review && tempItem("aktif")?.safety == .locked)
        var unknown = use; unknown.known = false
        check("tak dapat pastikan sesi aktif: semua sesi dikunci",
              !AITools.scan(home: home, tmp: tmp, live: unknown).contains { $0.safety != .locked && $0.action.isIdle })

        var cats = Catalog.blank()
        let grp = CleanItem(name: "g", path: tmp, detail: "", size: 1, safety: .safe, action: .idle(paths: [tmp + "/s/111"], trash: false), selected: true)
        let holds = CleanItem(name: "h", path: tmp, detail: "", size: 1, safety: .safe, action: .idle(paths: [tmp + "/s/222"], trash: false), selected: true)
        cats[cats.firstIndex { $0.id == "ai" }!].items = [grp, holds]
        cats[cats.firstIndex { $0.id == "worktree" }!].items = [CleanItem(name: "w", path: tmp + "/s/222/repo", detail: "", size: 1, safety: .locked, action: .worktree(repo: root), selected: false)]
        Dedupe.apply(&cats)
        let ai = cats.first { $0.id == "ai" }!.items
        check("nyah-pendua: hanya kumpulan yang mengandungi worktree dikunci", ai.first { $0.name == "g" }?.safety == .safe && ai.first { $0.name == "h" }?.safety == .locked)

        // --- bersih: disemak semula sejurus sebelum dibuang
        file(wt + "/\(reopened).jsonl", days: 0)
        let all = CleanItem(name: "sesi", path: proj, detail: "", size: 0, safety: .review,
                            action: .idle(paths: [proj + "/\(old60).jsonl", proj + "/\(old60)", proj + "/\(live).jsonl", wt + "/\(reopened).jsonl"], trash: false), selected: true)
        let r = Cleaner.run(all, live: use)
        check("bersih: sesi lama dibuang", !fm.fileExists(atPath: proj + "/\(old60).jsonl") && !fm.fileExists(atPath: proj + "/\(old60)"))
        check("bersih: sesi hidup dan sesi yang dibuka semula selepas scan kekal", fm.fileExists(atPath: proj + "/\(live).jsonl") && fm.fileExists(atPath: wt + "/\(reopened).jsonl"))
        check("bersih: yang dilangkau dilaporkan, saiz hanya yang dibuang", r.error?.contains("2 dilangkau") == true && r.removed > 55 << 20 && r.removed < 70 << 20)
        if let t = tempItem("lebih 7") { _ = Cleaner.run(t, live: use) }
        check("bersih: scratchpad lama dibuang, yang lain kekal", !fm.fileExists(atPath: tmp + "/s/111") && fm.fileExists(atPath: tmp + "/s/222") && fm.fileExists(atPath: tmp + "/s/333"))

        // --- build output
        let app = home + "/kedai/mobile"
        let g = { (a: [String]) in _ = Shell.run(Scanner.git, ["-C", home + "/kedai", "-c", "user.name=t", "-c", "user.email=t@t"] + a) }
        file(app + "/pubspec.yaml", mb: 0); file(app + "/build/x.bin", mb: 60, days: 30); age(app + "/build", 30)
        file(app + "/.dart_tool/x.bin", mb: 60, days: 1)
        file(home + "/kedai/rel/pubspec.yaml", mb: 0); file(home + "/kedai/rel/build/app/outputs/bundle/release/app.aab", mb: 60, days: 30)
        file(home + "/kedai/web/package.json", mb: 0); file(home + "/kedai/web/build/sumber.bin", mb: 60, days: 30)
        file(home + "/kedai/ios/Podfile", mb: 0); file(home + "/kedai/ios/Pods/lib.bin", mb: 60, days: 30)
        try? "/mobile/build\n.dart_tool\n/rel/build\n".write(toFile: home + "/kedai/.gitignore", atomically: true, encoding: .utf8)
        g(["init", "-q", "-b", "main"]); g(["add", "ios"]); g(["commit", "-q", "-m", "pods"])
        ProjectWalk.reset()
        let b = ProjectWalk.buildItems(home: home, busy: [])
        func bi(_ s: String) -> CleanItem? { b.first { $0.path.hasSuffix(s) } }
        check("build: lama dan diabaikan git = selamat", bi("mobile/build")?.safety == .safe)
        check("build: baru dibina atau ada fail release = semak", bi(".dart_tool")?.safety == .review && bi("rel/build")?.safety == .review)
        check("build: folder 'build' tanpa projek dan Pods yang di-commit tak disenaraikan", bi("web/build") == nil && bi("Pods") == nil)
        check("build: projek yang sedang dibuka = semak", ProjectWalk.buildItems(home: home, busy: [app]).first { $0.path.hasSuffix("mobile/build") }?.safety == .review)
        check("repo dalam subfolder dijumpai", { fm.createFile(atPath: root + "/x", contents: nil); _ = Shell.run(Scanner.git, ["init", "-q", home + "/kerja/klien/laman"]); return Scanner.repos(home: home).contains(home + "/kerja/klien/laman") }())

        // --- Docker
        let d = DockerScan.parse(#"{"Reclaimable":"4.967GB (31%)","Type":"Images"}"# + "\n" + #"{"Reclaimable":"3.365GB (32%)","Type":"Local Volumes"}"# + "\n" + #"{"Reclaimable":"7.711GB","Type":"Build Cache"}"# + "\n" + #"{"Reclaimable":"0B","Type":"Containers"}"#, path: root)
        check("Docker: saiz dihuraikan, volume sentiasa dikunci", d.count == 3 && d[0].size == 4_967_000_000 && d[1].safety == .locked && d[2].safety == .safe && d[2].size == 7_711_000_000)
        check("Docker: tindakan volume tak wujud", DockerScan.prune("none") != nil && DockerScan.prune("volume") != nil)

        // --- amaran disk
        let now = Date()
        check("amaran: tahap", DiskAlert.level(free: 60_000_000_000, lowGB: 50) == .ok && DiskAlert.level(free: 40_000_000_000, lowGB: 50) == .low && DiskAlert.level(free: 9_000_000_000, lowGB: 50) == .critical)
        check("amaran: had asal ikut saiz disk", DiskAlert.defaultGB(total: 994_000_000_000) == 50 && DiskAlert.defaultGB(total: 251_000_000_000) == 30 && DiskAlert.defaultGB(total: 60_000_000_000) == 10)
        check("amaran: rendah sekali sehari, bertambah teruk terus dihantar",
              DiskAlert.shouldNotify(.low, last: .ok, at: nil) && !DiskAlert.shouldNotify(.low, last: .low, at: now.addingTimeInterval(-3600), now: now)
              && DiskAlert.shouldNotify(.critical, last: .low, at: now.addingTimeInterval(-60), now: now) && !DiskAlert.shouldNotify(.critical, last: .critical, at: now.addingTimeInterval(-3600), now: now)
              && DiskAlert.shouldNotify(.critical, last: .critical, at: now.addingTimeInterval(-5 * 3600), now: now) && !DiskAlert.shouldNotify(.ok, last: .ok, at: nil))
        check("amaran: hidup secara asal", Prefs.lowDiskAlert)

        // --- runtime dengan simulator hidup
        let devs = SimScan.parseDevices(#"{"devices":{"R.iOS-1-0":[{"udid":"a","name":"A","state":"Booted","isAvailable":true}]}}"#)
        check("simulator: runtime yang sedang digunakan dikesan", SimScan.parseRuntimes(#"{"I":{"runtimeIdentifier":"R.iOS-1-0","sizeBytes":5,"deletable":true}}"#, devices: devs).first?.booted == 1)

        // --- kiraan ruang: Trash bukan "dibebaskan"
        let t1 = root + "/ke-trash-\(uid())", t2 = root + "/padam"
        file(t1, mb: 1); file(t2, mb: 1)
        MainActor.assumeIsolated {
            let s = AppState()
            let c = s.categories.firstIndex { $0.id == "home" }!
            let lockedItem = CleanItem(name: "kunci", path: root + "/kunci", detail: "", size: 9, safety: .locked, action: .trash, selected: false)
            s.categories[c].items = [CleanItem(name: "a", path: t1, detail: "", size: 1000, safety: .review, action: .trash, selected: false),
                                     CleanItem(name: "b", path: t2, detail: "", size: 500, safety: .review, action: .delete, selected: false), lockedItem]
            s.select("home") { _ in true }
            check("pilih semua tak pernah memilih item dikunci", s.categories[c].selectedItems.count == 2)
            s.clean(categoryID: "home")
            let end = Date().addingTimeInterval(10)
            while Date() < end, s.cleaning { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            check("kiraan: 500 dibebaskan, 1000 dalam Trash", s.lastFreed == 500 && s.lastTrashed == 1000)
            check("kiraan: history tak mengira Trash sebagai dibebaskan", History.totalFreed == 500 && History.all().first?.trashed == 1000)
        }
        try? fm.removeItem(atPath: NSHomeDirectory() + "/.Trash/" + (t1 as NSString).lastPathComponent)

        print(ok ? "SEMUA LULUS" : "ADA YANG GAGAL")
        if !ok { exit(1) }
    }
}

extension CleanAction {
    var isIdle: Bool { if case .idle = self { return true }; return false }
}
