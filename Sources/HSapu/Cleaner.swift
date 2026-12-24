import Foundation

struct CleanResult {
    var error: String?
    /// Saiz yang benar-benar dibuang. Mungkin lebih kecil daripada saiz item jika sebahagian gagal atau dilangkau.
    var removed: Int64
}

enum Cleaner {
    /// Returns nil on success, or a short error message.
    /// `toTrash`: alih ke Tong Sampah dan bukannya padam terus, supaya boleh dipulihkan.
    /// Tong Sampah sendiri sentiasa dikosongkan terus.
    static func perform(_ item: CleanItem, toTrash: Bool = false) -> String? { run(item, toTrash: toTrash).error }

    static func run(_ item: CleanItem, toTrash: Bool = false, live: LiveUse? = nil) -> CleanResult {
        var result: CleanResult
        if case .idle(let paths, let trash) = item.action {
            result = idle(item, paths, trash: trash || toTrash, live: live ?? LiveUse.read())
        } else {
            let e = performRaw(item, toTrash: toTrash)
            result = CleanResult(error: e, removed: item.size)
            if e != nil {
                switch item.action {
                case .delete, .deleteContents:
                    let left = Scanner.exists(item.path) ? Scanner.size(item.path) : 0
                    result.removed = max(0, item.size - left)
                default: result.removed = 0
                }
            }
        }
        // Saiz yang dicache untuk laluan ini kini lapuk.
        SizeCache.invalidate(item.path)
        if case .trashList(let paths) = item.action { paths.forEach { SizeCache.invalidate($0) } }
        return result
    }

    /// Sesi mungkin dibuka semula selepas scan. Semak setiap satu sejurus sebelum membuangnya.
    private static func idle(_ item: CleanItem, _ paths: [String], trash: Bool, live: LiveUse) -> CleanResult {
        let fm = FileManager.default
        let present = paths.filter { fm.fileExists(atPath: $0) }
        let sizes = Scanner.sizesTogether(present)
        var removed: Int64 = 0
        var skipped = 0, failed = 0
        for p in present {
            if live.uses(p) || Exclusions.isExcluded(p) || Idle.touched(p, days: 1) { skipped += 1; continue }
            do {
                if trash { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) } else { try fm.removeItem(atPath: p) }
                removed += sizes[p] ?? 0
            } catch { failed += 1 }
        }
        var msg = [String]()
        if skipped > 0 { msg.append("\(skipped) dilangkau sebab sedang digunakan") }
        if failed > 0 { msg.append("\(failed) tak dapat dibuang") }
        return CleanResult(error: msg.isEmpty ? nil : "\(item.name): " + msg.joined(separator: ", "), removed: removed)
    }

    private static func performRaw(_ item: CleanItem, toTrash: Bool) -> String? {
        let fm = FileManager.default
        let useTrash = toTrash && !item.isTrash
        func remove(_ path: String) throws {
            if useTrash { try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) } else { try fm.removeItem(atPath: path) }
        }
        do {
            switch item.action {
            case .delete:
                try remove(item.path)
                if item.path.hasSuffix(".avd") {
                    try? remove(String(item.path.dropLast(4)) + ".ini")
                }
            case .deleteContents:
                var failed = 0
                for c in try fm.contentsOfDirectory(atPath: item.path) {
                    do { try remove(item.path + "/" + c) } catch { failed += 1 }
                }
                if failed > 0 { return "\(item.name): \(failed) item tak dapat dipadam" }
            case .trash:
                try fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
            case .trashList(let paths):
                var failed = 0
                for p in paths {
                    do { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) } catch { failed += 1 }
                }
                if failed > 0 { return "\(item.name): \(failed) fail tak dapat dialih" }
            case .worktree(let repo):
                // Senarai mungkin datang daripada scan lama: semak status sekali lagi. git sendiri menolak fail belum commit.
                let st = WorktreeStatus.read(item.path, bases: WorktreeStatus.bases(repo), busy: WorktreeStatus.busyFolders())
                if st.inUse { return "\(item.name): sedang digunakan" }
                if st.valid, st.detached, st.unpushed > 0 { return "\(item.name): \(st.unpushed) commit tanpa branch" }
                let r = Shell.run(Scanner.git, ["-C", repo, "worktree", "remove", item.path], mergeErr: true)
                if r.status != 0 {
                    return "\(item.name): \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))"
                }
            case .simulatorErase:
                // Simulator yang hidup tak dimatikan dan tak disentuh.
                let devices = SimScan.parseDevices(SimScan.ctl(["list", "devices", "-j"], timeout: 40).out).filter { !$0.booted && $0.available }
                var failed = 0
                for d in devices where SimScan.ctl(["erase", d.udid], timeout: 120).status != 0 { failed += 1 }
                if devices.isEmpty { return "\(item.name): tiada simulator dimatikan" }
                if failed > 0 { return "\(item.name): \(failed) simulator tak dapat di-erase" }
            case .simRuntime(let id):
                let devices = SimScan.parseDevices(SimScan.ctl(["list", "devices", "-j"], timeout: 40).out)
                let rt = SimScan.parseRuntimes(SimScan.ctl(["runtime", "list", "-j"], timeout: 40).out, devices: devices).first { $0.id == id }
                guard let rt else { return "\(item.name): runtime tak dijumpai" }
                if rt.booted > 0 { return "\(item.name): sedang digunakan oleh simulator yang hidup" }
                let r = SimScan.ctl(["runtime", "delete", id], timeout: 180)
                if r.status != 0 { return "\(item.name): \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))" }
            case .docker(let kind):
                return DockerScan.prune(kind)
            case .idle:
                return nil // dikendalikan oleh run()
            }
        } catch {
            return "\(item.name): \(error.localizedDescription)"
        }
        return nil
    }
}

enum SelfTest {
    static func run() {
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "sapu-selftest-" + UUID().uuidString
        var ok = true
        func check(_ label: String, _ cond: Bool) {
            print((cond ? "PASS " : "FAIL ") + label)
            if !cond { ok = false }
        }
        try? fm.createDirectory(atPath: root + "/a/sub", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/a/sub/f.bin", contents: Data(count: 4096))
        fm.createFile(atPath: root + "/a/g.bin", contents: Data(count: 4096))

        let contents = CleanItem(name: "a", path: root + "/a", detail: "", size: 0, safety: .safe, action: .deleteContents, selected: true)
        check("deleteContents tiada ralat", Cleaner.perform(contents) == nil)
        check("deleteContents kekalkan folder", fm.fileExists(atPath: root + "/a"))
        check("deleteContents kosongkan isi", ((try? fm.contentsOfDirectory(atPath: root + "/a")) ?? ["x"]).isEmpty)

        let del = CleanItem(name: "a", path: root + "/a", detail: "", size: 0, safety: .safe, action: .delete, selected: true)
        check("delete tiada ralat", Cleaner.perform(del) == nil)
        check("delete buang folder", !fm.fileExists(atPath: root + "/a"))

        let repo = root + "/repo"
        try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let g = Scanner.git
        _ = Shell.run(g, ["-C", repo, "init", "-q", "-b", "main"])
        fm.createFile(atPath: repo + "/x.txt", contents: Data("x".utf8))
        _ = Shell.run(g, ["-C", repo, "add", "."])
        _ = Shell.run(g, ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"])
        let wt = repo + "/.claude/worktrees/w1"
        _ = Shell.run(g, ["-C", repo, "worktree", "add", "-q", "-b", "feat", wt])
        check("worktree dicipta", fm.fileExists(atPath: wt))
        let w = CleanItem(name: "w1", path: wt, detail: "", size: 0, safety: .safe, action: .worktree(repo: repo), selected: true)
        check("worktree remove tiada ralat", Cleaner.perform(w) == nil)
        check("worktree dibuang", !fm.fileExists(atPath: wt))
        check("branch kekal", Shell.run(g, ["-C", repo, "rev-parse", "--verify", "--quiet", "feat"]).status == 0)

        let wt2 = repo + "/.claude/worktrees/w2"
        _ = Shell.run(g, ["-C", repo, "worktree", "add", "-q", "-b", "feat2", wt2])
        fm.createFile(atPath: wt2 + "/new.txt", contents: Data("n".utf8))
        let w2 = CleanItem(name: "w2", path: wt2, detail: "", size: 0, safety: .safe, action: .worktree(repo: repo), selected: true)
        check("worktree kotor ditolak", Cleaner.perform(w2) != nil && fm.fileExists(atPath: wt2))

        try? fm.removeItem(atPath: root)
        print(ok ? "SEMUA LULUS" : "ADA YANG GAGAL")
    }
}
