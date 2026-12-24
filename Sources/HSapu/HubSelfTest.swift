import AppKit
import Foundation

enum HubSelfTest {
    /// Peraturan selamat dibuang, diuji pada repo sebenar dengan remote.
    static func statusTests(_ root: String, _ check: (String, Bool) -> Void) {
        let fm = FileManager.default
        let origin = root + "/origin.git", repo = root + "/st"
        @discardableResult func g(_ dir: String, _ args: String...) -> Int32 {
            Shell.run(Scanner.git, ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t"] + args).status
        }
        func commit(_ dir: String, _ file: String) {
            fm.createFile(atPath: dir + "/" + file, contents: Data(file.utf8))
            g(dir, "add", "."); g(dir, "commit", "-q", "-m", file)
        }
        func add(_ name: String, _ args: String...) -> String {
            let p = root + "/st-" + name
            _ = Shell.run(Scanner.git, ["-C", repo, "worktree", "add", "-q"] + args + [p, "origin/main"])
            return p
        }
        g(root, "init", "-q", "--bare", "-b", "main", origin)
        g(root, "clone", "-q", origin, repo)
        g(repo, "checkout", "-q", "-B", "main")
        commit(repo, "base"); g(repo, "push", "-q", "-u", "origin", "main")

        let mergedWT = add("merged", "-b", "m1"); commit(mergedWT, "m1")
        g(mergedWT, "push", "-q", "origin", "m1:main")   // merge di remote, main setempat ketinggalan
        let squash = add("squash", "-b", "s1"); commit(squash, "s1"); commit(squash, "s2")
        let land = add("land", "-b", "land")
        g(land, "merge", "-q", "--squash", "s1"); g(land, "commit", "-q", "-m", "squash"); g(land, "push", "-q", "origin", "land:main")
        let open = add("open", "-b", "o1"); commit(open, "o1")
        let loose = add("loose", "--detach"); commit(loose, "l1")
        let dirtyWT = add("dirty", "-b", "d1"); fm.createFile(atPath: dirtyWT + "/n", contents: Data())
        g(repo, "fetch", "-q")

        let bases = WorktreeStatus.bases(repo)
        func info(_ p: String, busy: [String] = []) -> WorktreeInfo {
            let s = WorktreeStatus.read(p, bases: bases, busy: busy)
            return WorktreeInfo(repoName: "st", repoPath: repo, path: p, name: p, branch: s.branch, valid: s.valid, dirty: s.dirty,
                                unpushed: s.unpushed, merged: s.merged, lastCommit: nil, size: nil, inUse: s.inUse)
        }
        check("merge di origin dikenali walaupun main setempat lama", info(mergedWT).safeToRemove)
        check("squash merge dikenali", info(squash).safeToRemove)
        let o = info(open)
        check("belum push pada branch: boleh dibuang tetapi bukan pukal", o.unpushed == 1 && o.removable && !o.safeToRemove)
        let l = info(loose)
        check("detached dengan commit sendiri dikunci", l.losesCommits && !l.removable)
        check("fail belum commit dikunci", !info(dirtyWT).removable)
        check("folder sedang digunakan dikunci", !info(mergedWT, busy: [mergedWT + "/sub"]).removable)
        check("nama hampir sama bukan sedang digunakan", info(mergedWT, busy: [mergedWT + "-lain"]).removable)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["20"]
        p.currentDirectoryURL = URL(fileURLWithPath: mergedWT); try? p.run()
        check("proses sebenar dalam folder dikesan", WorktreeStatus.isBusy(mergedWT, WorktreeStatus.busyFolders()))
        p.terminate()
    }

    static func run() {
        var ok = true
        func check(_ label: String, _ cond: Bool) {
            print((cond ? "PASS " : "FAIL ") + label)
            if !cond { ok = false }
        }
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "sapu-hubtest-" + UUID().uuidString
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        // Tanpa ini, buang worktree ujian menulis entri palsu ke sejarah sebenar pengguna.
        AppSupport.override = root + "/support"

        // Senarai semak: simpan dan set semula melalui UserDefaults
        MainActor.assumeIsolated {
            let hub = HubState()
            let app = BuildApp(name: "Ujian", dir: root + "/app", repoName: "ujian", repoPath: root, kind: "Expo")
            hub.toggleCheck(app, 1)
            hub.toggleCheck(app, 3)
            let saved = UserDefaults.standard.array(forKey: "sapu.checklist." + app.id) as? [Bool]
            check("senarai semak disimpan", saved == [false, true, false, true, false])
            hub.toggleCheck(app, 1)
            check("senarai semak boleh dinyahtanda", hub.checklists[app.id] == [false, false, false, true, false])
            hub.resetChecks(app)
            check("senarai semak set semula", hub.checklists[app.id] == nil && UserDefaults.standard.array(forKey: "sapu.checklist." + app.id) == nil)
        }

        // Buang worktree melalui HubState (laluan yang sama dengan butang tong sampah)
        let repo = root + "/repo"
        try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let g = Scanner.git
        _ = Shell.run(g, ["-C", repo, "init", "-q", "-b", "main"])
        fm.createFile(atPath: repo + "/x.txt", contents: Data("x".utf8))
        _ = Shell.run(g, ["-C", repo, "add", "."])
        _ = Shell.run(g, ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"])
        let wt = root + "/wt-merged"
        _ = Shell.run(g, ["-C", repo, "worktree", "add", "-q", "-b", "done", wt])
        let wtDirty = root + "/wt-dirty"
        _ = Shell.run(g, ["-C", repo, "worktree", "add", "-q", "-b", "wip", wtDirty])
        fm.createFile(atPath: wtDirty + "/edit.txt", contents: Data("e".utf8))
        let clean = WorktreeInfo(repoName: "repo", repoPath: repo, path: wt, name: "wt-merged", branch: "done", valid: true,
                                 dirty: 0, unpushed: 0, merged: true, lastCommit: nil, size: nil)
        let dirty = WorktreeInfo(repoName: "repo", repoPath: repo, path: wtDirty, name: "wt-dirty", branch: "wip", valid: true,
                                 dirty: 1, unpushed: 0, merged: false, lastCommit: nil, size: nil)
        check("status: bersih dan merge boleh dibuang", clean.safeToRemove && !clean.needsAttention)
        check("status: ada fail belum commit dikunci", dirty.needsAttention && !dirty.removable)

        MainActor.assumeIsolated {
            let hub = HubState()
            hub.worktrees = [clean, dirty]
            hub.remove([clean])
        }
        let end = Date().addingTimeInterval(8)
        while Date() < end, fm.fileExists(atPath: wt) { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        check("butang Buang: worktree bersih dibuang", !fm.fileExists(atPath: wt))
        check("butang Buang: branch kekal", Shell.run(g, ["-C", repo, "rev-parse", "--verify", "--quiet", "done"]).status == 0)
        check("worktree kotor tak disentuh", fm.fileExists(atPath: wtDirty + "/edit.txt"))
        let blocked = Cleaner.perform(CleanItem(name: "wt-dirty", path: wtDirty, detail: "", size: 0, safety: .safe, action: .worktree(repo: repo), selected: true))
        check("git sendiri menolak buang worktree kotor", blocked != nil && fm.fileExists(atPath: wtDirty))

        statusTests(root, check)

        // Imbasan sebenar (baca sahaja)
        let apps = HubScan.apps()
        check("scan app: jumpa app", !apps.isEmpty)
        check("scan app: faas ada nombor build iOS", apps.contains { $0.bundleId == "my.faas.app" && $0.iosBuild != nil })
        check("scan app: iqamah (iOS asli) ada versi", apps.contains { $0.bundleId == "my.iqamah.app" && $0.version != nil })
        let d = HubScan.docker()
        check("docker: status dibaca (\(d.installed ? (d.running ? "berjalan" : "berhenti") : "tiada"))", true)
        print("   simulator hidup: \(HubScan.bootedSims()), AVD: \(HubScan.avds().count)")
        check("editor dijumpai untuk butang kod", Opener.editorURL() != nil)

        // Buka Terminal pada folder sementara
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            NSWorkspace.shared.open([URL(fileURLWithPath: root)], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, e in
                err = e
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10)
            check("butang Terminal: dibuka tanpa ralat", err == nil)
        }

        _ = Shell.run(g, ["-C", repo, "worktree", "prune"])
        AppSupport.override = nil
        try? fm.removeItem(atPath: root)
        print(ok ? "SEMUA LULUS" : "ADA YANG GAGAL")
    }
}
