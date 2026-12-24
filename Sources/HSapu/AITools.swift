import Foundation

/// Apa yang sedang digunakan oleh Claude dan Codex sekarang.
/// Kalau tak dapat dipastikan (`known == false`), semua sesi dianggap aktif.
struct LiveUse {
    var ids: Set<String> = []
    var open: [String] = []
    var known = true

    private static let uuid = try! NSRegularExpression(pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")

    static func uuids(_ s: String) -> [String] {
        let ns = s as NSString
        return uuid.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    static func read(home: String = Scanner.home) -> LiveUse {
        var u = LiveUse()
        // Claude Code menulis satu fail bagi setiap proses yang hidup.
        let dir = home + "/.claude/sessions"
        for f in Scanner.children(dir) where f.hasSuffix(".json") {
            guard let d = FileManager.default.contents(atPath: dir + "/" + f),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let pid = o["pid"] as? Int, let id = o["sessionId"] as? String else { continue }
            if kill(pid_t(pid), 0) == 0 || errno == EPERM { u.ids.insert(id.lowercased()) }
        }
        let ps = Shell.run("/bin/ps", ["-axo", "command="], timeout: 10)
        u.ids.formUnion(uuids(ps.out.lowercased()))
        // -n -P: tanpa carian DNS, yang boleh mengambil puluhan saat.
        let r = Shell.run("/usr/sbin/lsof", ["-w", "-n", "-P", "-u", "\(getuid())", "-Fn"], timeout: 30)
        u.open = r.out.split(separator: "\n").compactMap { l in
            guard l.hasPrefix("n/"), l.contains("/.claude/") || l.contains("/.codex/") || l.contains("/tmp/claude-") else { return nil }
            return String(l.dropFirst())
        }
        u.known = ps.status == 0 && r.out.contains("\nn/")
        return u
    }

    func uses(_ path: String) -> Bool {
        if !known { return true }
        let name = (path as NSString).lastPathComponent.lowercased()
        if Self.uuids(name).contains(where: { ids.contains($0) }) { return true }
        return open.contains { $0 == path || $0.hasPrefix(path + "/") }
    }
}

enum Idle {
    /// Benar jika apa-apa di dalam `path` diubah dalam tempoh `days` hari, atau tak dapat dipastikan.
    static func touched(_ path: String, days: Int, depth: Int = 0) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return true }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        if (a[.modificationDate] as? Date).map({ $0 >= cutoff }) ?? true { return true }
        guard (a[.type] as? FileAttributeType) == .typeDirectory else { return false }
        var args = [path]
        if depth > 0 { args += ["-maxdepth", "\(depth)"] }
        let r = Shell.run("/usr/bin/find", args + ["-mtime", "-\(days)d", "-print", "-quit"], timeout: 40)
        return r.status != 0 || !r.out.isEmpty
    }

    static func contains(_ path: String, names: [String], depth: Int) -> Bool {
        var expr = ["("]
        for (i, n) in names.enumerated() { expr += (i > 0 ? ["-o"] : []) + ["-name", n] }
        let r = Shell.run("/usr/bin/find", [path, "-maxdepth", "\(depth)"] + expr + [")", "-print", "-quit"], timeout: 40)
        return r.status != 0 || !r.out.isEmpty
    }
}

/// Sesi, fail sementara dan cache Claude serta Codex.
/// Hanya lokasi yang dikenali ditawarkan. Pangkalan data, tetapan dan memori tak pernah boleh dipilih.
enum AITools {
    static let bands: [(max: Int, label: String)] = [(7, "1–7 hari"), (30, "8–30 hari"), (90, "31–90 hari"), (Int.max, "lebih 90 hari")]

    static func band(_ date: Date, now: Date = Date()) -> Int {
        let days = now.timeIntervalSince(date) / 86400
        return bands.firstIndex { days <= Double($0.max) } ?? bands.count - 1
    }

    struct Session {
        var project: String
        var root: String
        var paths: [String]
        var date: Date
        var size: Int64 = 0
    }

    static func mtime(_ p: String) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date) ?? Date()
    }

    static func scan(home: String = Scanner.home, tmp: String = "/private/tmp/claude-\(getuid())", live: LiveUse? = nil) -> [CleanItem] {
        let live = live ?? LiveUse.read(home: home)
        var items = [CleanItem]()
        items += sessions(claudeSessions(home), label: "Sesi Claude", live: live)
        items += sessions(codexSessions(home), label: "Sesi Codex", live: live)
        items += temp(tmp, live: live)
        items += extras(home)
        return items
    }

    static func claudeSessions(_ home: String) -> [Session] {
        let root = home + "/.claude/projects"
        let prefix = home.replacingOccurrences(of: "/", with: "-")
        var out = [Session]()
        for proj in Scanner.children(root) where Scanner.isDir(root + "/" + proj) {
            var name = proj
            if name.hasPrefix(prefix) { name = String(name.dropFirst(prefix.count)) }
            if let r = name.range(of: "--claude-worktrees-") { name = String(name[..<r.lowerBound]) }
            while name.hasPrefix("-") { name.removeFirst() }
            if name.isEmpty { name = "~" }
            var byID = [String: [String]]()
            for c in Scanner.children(root + "/" + proj) {
                let base = c.hasSuffix(".jsonl") ? String(c.dropLast(6)) : c
                // Hanya <uuid>.jsonl dan folder <uuid>. Folder "memory" ialah nota kekal, tak disentuh.
                guard UUID(uuidString: base) != nil else { continue }
                byID[base, default: []].append(root + "/" + proj + "/" + c)
            }
            for (_, p) in byID {
                out.append(Session(project: name, root: root + "/" + proj, paths: p.sorted(), date: p.map(mtime).max() ?? Date()))
            }
        }
        return out
    }

    static func codexSessions(_ home: String) -> [Session] {
        var out = [Session]()
        for (dir, name) in [("sessions", ""), ("archived_sessions", "arkib")] {
            let root = home + "/.codex/" + dir
            guard let en = FileManager.default.enumerator(atPath: root) else { continue }
            for case let f as String in en where (f as NSString).lastPathComponent.hasPrefix("rollout-") && f.contains(".jsonl") {
                let p = root + "/" + f
                out.append(Session(project: name, root: root, paths: [p], date: mtime(p)))
            }
        }
        return out
    }

    static func sessions(_ list: [Session], label: String, live: LiveUse) -> [CleanItem] {
        let list = list.filter { s in !s.paths.contains { Exclusions.isExcluded($0) } }
        guard !list.isEmpty else { return [] }
        let sz = Scanner.sizesTogether(list.flatMap { $0.paths })
        var groups = [String: [Session]]()
        var active: [Session] = []
        for var s in list {
            s.size = s.paths.reduce(0) { $0 + (sz[$1] ?? 0) }
            if Date().timeIntervalSince(s.date) < 86400 || s.paths.contains(where: { live.uses($0) }) { active.append(s); continue }
            groups["\(band(s.date))|\(s.project)", default: []].append(s)
        }
        var items = [CleanItem]()
        func add(_ g: [Session], _ project: String, _ b: Int) {
            let size = g.reduce(Int64(0)) { $0 + $1.size }
            guard size >= Scanner.MB else { return }
            let title = project.isEmpty ? label : "\(label): \(project)"
            let root = g.map { $0.root }.min { $0.count < $1.count } ?? ""
            items.append(CleanItem(name: "\(title) · \(bands[b].label)", path: root,
                                   detail: "\(g.count) sesi · chat ini tak boleh disambung lagi · dialih ke Trash",
                                   size: size, safety: .review, action: .idle(paths: g.flatMap { $0.paths }, trash: true), selected: false,
                                   kind: label, lastUsed: g.map { $0.date }.max()))
        }
        // Projek kecil dikumpul supaya senarai tak penuh dengan baris beberapa MB.
        var small = [Int: [Session]]()
        for (key, g) in groups {
            let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let b = Int(parts[0]) ?? 0
            if g.reduce(Int64(0), { $0 + $1.size }) < 50 * Scanner.MB, !parts[1].isEmpty { small[b, default: []] += g } else { add(g, parts[1], b) }
        }
        for (b, g) in small { add(g, "projek kecil", b) }
        if !active.isEmpty {
            items.append(CleanItem(name: "\(label) · aktif", path: active[0].root,
                                   detail: live.known ? "\(active.count) sesi sedang dibuka atau digunakan dalam 24 jam, tak disentuh"
                                                      : "Tak dapat pastikan sesi yang aktif, jadi semuanya dikunci",
                                   size: active.reduce(0) { $0 + $1.size }, safety: .locked, action: .idle(paths: [], trash: true), selected: false,
                                   kind: label, lastUsed: active.map { $0.date }.max()))
        }
        return items
    }

    /// Scratchpad dan output kerja Claude Code. macOS hanya mengosongkannya selepas restart.
    static func temp(_ root: String, live: LiveUse) -> [CleanItem] {
        var dirs = [String]()
        for c in Scanner.children(root) where Scanner.isDir(root + "/" + c) {
            if c == "s" || c.hasPrefix("-") {
                dirs += Scanner.children(root + "/" + c).map { root + "/" + c + "/" + $0 }.filter { Scanner.isDir($0) }
            }
        }
        dirs = dirs.filter { !Exclusions.isExcluded($0) }
        guard !dirs.isEmpty else { return [] }
        let sz = Scanner.sizesTogether(dirs)
        var state = [Int](repeating: 0, count: dirs.count) // 0 aktif, 1 baru, 2 ada git, 3 lama
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: dirs.count) { i in
            let d = dirs[i]
            let v: Int
            if live.uses(d) || Idle.touched(d, days: 1) { v = 0 }
            else if Idle.contains(d, names: [".git"], depth: 10) { v = 2 }
            else { v = Idle.touched(d, days: 7) ? 1 : 3 }
            lock.lock(); state[i] = v; lock.unlock()
        }
        let defs: [(Int, String, String, Safety)] = [
            (3, "lebih 7 hari", "Scratchpad sesi lama, tak digunakan lagi", .safe),
            (1, "1–7 hari", "Scratchpad sesi baru-baru ini", .review),
            (2, "ada projek git", "Mungkin ada kod yang belum di-push, semak dalam Finder dulu", .review),
            (0, "aktif", "Digunakan dalam 24 jam, tak disentuh", .locked),
        ]
        return defs.compactMap { d in
            let p = dirs.indices.filter { state[$0] == d.0 }.map { dirs[$0] }
            let size = p.reduce(Int64(0)) { $0 + (sz[$1] ?? 0) }
            guard size >= 5 * Scanner.MB else { return nil }
            return CleanItem(name: "Fail sementara Claude · \(d.1)", path: p.count == 1 ? p[0] : root, detail: "\(p.count) folder · \(d.2)",
                             size: size, safety: d.3, action: .idle(paths: d.3 == .locked ? [] : p, trash: false), selected: d.3 == .safe,
                             kind: "Fail sementara", lastUsed: p.map(mtime).max())
        }
    }

    static func extras(_ home: String) -> [CleanItem] {
        let c = home + "/.claude/", x = home + "/.codex/", app = home + "/Library/Application Support/Claude/"
        let claudeOpen = Shell.run("/usr/bin/pgrep", ["-f", "/Claude.app/Contents/MacOS/Claude"], timeout: 5).status != 1
        let closeFirst = "Tutup app Claude dulu, kemudian scan semula"
        var defs: [(String, String, String, Safety, CleanAction, String)] = [
            ("Log debug Claude", c + "debug", "Log lama, dibina semula", .safe, .deleteContents, "Cache"),
            ("Fail dimuat naik ke Claude", c + "uploads", "Salinan fail yang dilampirkan dalam chat · dialih ke Trash", .review, .trash, "Data"),
            ("Checkpoint fail Claude", c + "file-history", "Untuk undur suntingan dalam sesi lama · dialih ke Trash", .review, .trash, "Data"),
            ("Gambar Codex", x + "generated_images", "Gambar yang Codex hasilkan. Semak dulu, mungkin ada yang nak disimpan · dialih ke Trash", .review, .trash, "Data"),
            ("Visualisasi Codex", x + "visualizations", "Carta dan halaman yang Codex hasilkan · dialih ke Trash", .review, .trash, "Data"),
            ("Build simulator Claude", app + "simulator-builds", "Hasil build app untuk panel simulator · dialih ke Trash", .review, .trash, "Cache"),
            ("VM Cowork Claude", app + "vm_bundles", "Diurus oleh app Claude, tak disentuh", .locked, .trash, "Data"),
        ]
        for n in ["Cache", "Cache.noindex", "Code Cache", "GPUCache"] {
            defs.append(("App Claude: \(n)", app + n, claudeOpen ? closeFirst : "Cache app, dibina semula", claudeOpen ? .locked : .safe, .deleteContents, "Cache"))
        }
        for f in Scanner.children(home + "/.codex") where f.hasSuffix(".sqlite") {
            defs.append(("Pangkalan data Codex: \(f)", x + f, "Codex rosak jika fail ini dibuang, tak disentuh", .locked, .trash, "Data"))
        }
        let sz = Scanner.sizesTogether(defs.map { $0.1 }.filter { Scanner.exists($0) })
        return defs.compactMap { d in
            guard let s = sz[d.1], s >= (d.3 == .locked ? 200 : 20) * Scanner.MB else { return nil }
            return CleanItem(name: d.0, path: d.1, detail: d.2, size: s, safety: d.3, action: d.4, selected: d.3 == .safe, kind: d.5)
        }
    }
}

// MARK: hasil build dan node_modules

/// Satu jalan semua projek, dikongsi oleh kategori "Build output" dan "node_modules".
enum ProjectWalk {
    private static let lock = NSLock()
    private static var cached: (at: Date, home: String, modules: [String], builds: [String])?

    static func run(home: String = Scanner.home) -> (modules: [String], builds: [String]) {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached, c.home == home, Date().timeIntervalSince(c.at) < 60 { return (c.modules, c.builds) }
        var modules = [String](), builds = [String]()
        let tops = Scanner.children(home).filter { !$0.hasPrefix(".") && !Scanner.skipTop.contains($0) }.map { home + "/" + $0 }.filter(realDir)
        let inner = NSLock()
        DispatchQueue.concurrentPerform(iterations: tops.count) { i in
            var m = [String](), b = [String]()
            walk(tops[i], 0, &m, &b)
            inner.lock(); modules += m; builds += b; inner.unlock()
        }
        cached = (Date(), home, modules, builds)
        return (modules, builds)
    }

    static func reset() { lock.lock(); cached = nil; lock.unlock() }

    static func realDir(_ p: String) -> Bool {
        Scanner.isDir(p) && (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) == nil
    }

    /// Nama sahaja tak cukup ("build" mungkin kod sumber): fail projek yang menghasilkannya mesti ada di sebelah.
    static func isBuild(_ name: String, siblings s: Set<String>, parent: String) -> Bool {
        let gradle = s.contains("build.gradle") || s.contains("build.gradle.kts")
        switch name {
        case "Pods": return s.contains("Podfile")
        case ".next", ".turbo", ".nuxt", ".svelte-kit", ".parcel-cache": return s.contains("package.json")
        case ".dart_tool": return s.contains("pubspec.yaml")
        case ".build": return s.contains("Package.swift")
        case "target": return s.contains("Cargo.toml")
        case ".gradle", ".cxx": return gradle || s.contains("settings.gradle") || s.contains("settings.gradle.kts")
        case "DerivedData": return s.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        case "build": return gradle || s.contains("pubspec.yaml") || s.contains("Podfile")
            || s.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        default: return false
        }
    }

    private static func walk(_ dir: String, _ depth: Int, _ m: inout [String], _ b: inout [String]) {
        let names = Scanner.children(dir)
        let set = Set(names)
        for c in names {
            let p = dir + "/" + c
            if c == "node_modules" { if realDir(p) { m.append(p) }; continue }
            if isBuild(c, siblings: set, parent: dir) { if realDir(p) { b.append(p) }; continue }
            if c == ".claude" {
                let wt = p + "/worktrees"
                for w in Scanner.children(wt) where !w.hasPrefix(".") && realDir(wt + "/" + w) { walk(wt + "/" + w, 1, &m, &b) }
                continue
            }
            if c.hasPrefix(".") || depth >= 5 { continue }
            if realDir(p) { walk(p, depth + 1, &m, &b) }
        }
    }

    static func buildItems(home: String = Scanner.home, busy: [String]? = nil) -> [CleanItem] {
        let found = run(home: home).builds
        guard !found.isEmpty else { return [] }
        let busy = busy ?? WorktreeStatus.busyFolders()
        let sz = Scanner.fastSizes(found).filter { $0.value >= 50 * Scanner.MB }
        let paths = Array(sz.keys)
        var items = [CleanItem]()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: paths.count) { i in
            let p = paths[i]
            let project = (p as NSString).deletingLastPathComponent, name = (p as NSString).lastPathComponent
            // Folder yang di-commit bukan sekadar hasil build. Jangan tawarkan langsung.
            let tracked = Shell.run(Scanner.git, ["-C", project, "ls-files", "--", name], timeout: 20)
            if tracked.status == 0, !tracked.out.isEmpty { return }
            let ignored = Shell.run(Scanner.git, ["-C", project, "check-ignore", "-q", name], timeout: 20).status == 0
            var safety = Safety.review
            let note: String
            if WorktreeStatus.isBusy(project, busy) { note = "Projek sedang dibuka, dev server mungkin perlu dimulakan semula" }
            else if Idle.contains(p, names: ["*.ipa", "*.aab", "*.xcarchive", "*release*.apk"], depth: 12) { note = "Ada fail release (.ipa, .aab atau .apk) di dalam" }
            else if !ignored { note = "Tiada dalam .gitignore, semak dulu" }
            else if Idle.touched(p, days: 7, depth: 3) { note = "Dibina dalam 7 hari ini" }
            else if name == "Pods" { note = "Jalankan pod install untuk pasang semula" }
            else { safety = .safe; note = "Dibina semula pada build seterusnya" }
            let it = CleanItem(name: Scanner.short(project) + "/" + name, path: p, detail: note, size: sz[p] ?? 0,
                               safety: safety, action: .delete, selected: safety == .safe, kind: name)
            lock.lock(); items.append(it); lock.unlock()
        }
        return items
    }
}

// MARK: Docker

enum DockerScan {
    static func bin() -> String? {
        ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker", Scanner.home + "/.orbstack/bin/docker"]
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    /// "4.967GB (31%)" -> bait. Docker guna unit perpuluhan.
    static func bytes(_ s: String) -> Int64 {
        let t = s.split(separator: " ").first.map(String.init) ?? ""
        let num = t.prefix { $0.isNumber || $0 == "." }
        let mult: Double = ["B": 1, "kB": 1e3, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][String(t.dropFirst(num.count))] ?? 0
        return Int64((Double(num) ?? 0) * mult)
    }

    static func scan() -> [CleanItem] {
        guard let b = bin() else { return [] }
        let data = Scanner.home + "/Library/Containers/com.docker.docker"
        let r = Shell.run(b, ["system", "df", "--format", "{{json .}}"], timeout: 45)
        guard r.status == 0 else {
            let s = Scanner.exists(data) ? (Scanner.fastSizes([data])[data] ?? 0) : 0
            return [CleanItem(name: "Docker tak berjalan", path: Scanner.exists(data) ? data : b, detail: "Buka Docker, kemudian scan semula untuk lihat apa yang boleh dibuang",
                              size: s, safety: .locked, action: .docker("none"), selected: false, kind: "Docker")]
        }
        return parse(r.out, path: Scanner.exists(data) ? data : b)
    }

    static func parse(_ out: String, path: String) -> [CleanItem] {
        let defs: [String: (String, String, Safety, String)] = [
            "Build Cache": ("Build cache Docker", "Dibina semula pada docker build seterusnya", .safe, "builder"),
            "Images": ("Image Docker tak digunakan", "Tiada container menggunakannya. Image yang dibina sendiri perlu di-build semula", .review, "image"),
            "Containers": ("Container Docker yang berhenti", "Data di dalam container hilang, volume kekal", .review, "container"),
            "Local Volumes": ("Volume Docker tak digunakan", "Mungkin ada database, jadi HSapu tak sentuh. Buang sendiri dalam Docker", .locked, "none"),
        ]
        return out.split(separator: "\n").compactMap { l in
            guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any],
                  let t = o["Type"] as? String, let d = defs[t] else { return nil }
            let s = bytes(o["Reclaimable"] as? String ?? "")
            guard s >= 20_000_000 else { return nil }
            return CleanItem(name: d.0, path: path, detail: d.1, size: s, safety: d.2, action: .docker(d.3), selected: d.2 == .safe, kind: "Docker")
        }
    }

    static func prune(_ kind: String) -> String? {
        let args: [String]
        switch kind {
        case "builder": args = ["builder", "prune", "-a", "-f"]
        case "image": args = ["image", "prune", "-a", "-f"]
        case "container": args = ["container", "prune", "-f"]
        default: return "Docker: tiada tindakan"
        }
        guard let b = bin() else { return "Docker tak dipasang." }
        let r = Shell.run(b, args, mergeErr: true, timeout: 600)
        return r.status == 0 ? nil : "Docker: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))"
    }
}
