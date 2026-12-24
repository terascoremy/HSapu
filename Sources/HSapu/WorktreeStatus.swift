import Foundation

/// Satu-satunya tempat yang menentukan sama ada worktree selamat dibuang.
/// Dipakai oleh kategori "Worktree git" dan halaman Worktree, supaya kedua-duanya sentiasa sepakat.
///
/// Folder dibuang tetapi branch kekal, jadi commit pada branch bernama tak pernah hilang.
/// Yang benar-benar boleh hilang: fail belum commit, dan commit pada HEAD detached yang tiada di remote.
struct WorktreeStatus {
    var branch = ""
    var valid = false
    var dirty = 0
    var unpushed = 0
    var merged = false
    var inUse = false

    var detached: Bool { branch == "detached" }

    static let git = Scanner.git

    /// Branch utama untuk perbandingan. Rujukan remote didahulukan: `main` setempat selalunya
    /// ketinggalan, sebab PR di-merge di GitHub dan bukan di Mac ini.
    static func bases(_ repo: String) -> [String] {
        ["origin/HEAD", "origin/main", "origin/master", "main", "master"].filter {
            Shell.run(git, ["-C", repo, "rev-parse", "--verify", "--quiet", $0 + "^{commit}"]).status == 0
        }
    }

    /// Folder semasa setiap proses yang berjalan (terminal, dev server, sesi Claude).
    static func busyFolders() -> [String] {
        Shell.run("/usr/sbin/lsof", ["-w", "-d", "cwd", "-Fn"], timeout: 20).out
            .split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) } + composeFolders()
    }

    /// Folder docker compose bagi container yang sedang berjalan. Ia mungkin mount fail dari worktree.
    static func composeFolders() -> [String] {
        guard let docker = DockerScan.bin() else { return [] }
        return Shell.run(docker, ["ps", "--format", #"{{.Label "com.docker.compose.project.working_dir"}}"#], timeout: 6).out
            .split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") }
    }

    static func isBusy(_ path: String, _ busy: [String]) -> Bool {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        // lsof melaporkan laluan sebenar (/private/tmp), manakala Foundation membuang awalan /private.
        let roots = Set([path, real, "/private" + real])
        return busy.contains { b in roots.contains { b == $0 || b.hasPrefix($0 + "/") } }
    }

    static func read(_ path: String, bases: [String], busy: [String]) -> WorktreeStatus {
        var s = WorktreeStatus()
        func run(_ args: [String], timeout: Double = 0) -> (ok: Bool, out: String) {
            let r = Shell.run(git, ["--no-optional-locks", "-C", path] + args, timeout: timeout)
            return (r.status == 0, r.out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        s.inUse = isBusy(path, busy)
        let head = run(["rev-parse", "--abbrev-ref", "HEAD"])
        let status = run(["status", "--porcelain"])
        s.valid = head.ok && status.ok && FileManager.default.fileExists(atPath: path + "/.git")
        s.branch = head.out == "HEAD" ? "detached" : head.out
        s.dirty = status.out.split(separator: "\n").count
        guard s.valid else { return s }
        s.merged = bases.contains { run(["merge-base", "--is-ancestor", "HEAD", $0]).ok }
        if !s.merged, let base = bases.first { s.merged = squashMerged(base, run) }
        if !s.merged {
            // Dikira terhadap semua branch remote, bukan upstream sahaja: branch tanpa upstream
            // dulu dianggap "tiada apa belum push".
            let n = run(["rev-list", "--count", "HEAD", "--not", "--remotes"])
            s.unpushed = n.ok ? (Int(n.out) ?? 1) : 1
        }
        return s
    }

    /// "Squash and merge" mencipta commit baru, jadi commit asal tak pernah muncul dalam main.
    /// Himpunkan seluruh branch menjadi satu commit sementara dan tanya git sama ada patch yang sama sudah ada.
    private static func squashMerged(_ base: String, _ run: ([String], Double) -> (ok: Bool, out: String)) -> Bool {
        let mb = run(["merge-base", "HEAD", base], 10)
        guard mb.ok, !mb.out.isEmpty else { return false }
        let one = run(["-c", "user.name=HSapu", "-c", "user.email=hsapu@localhost",
                       "commit-tree", "HEAD^{tree}", "-p", mb.out, "-m", "hsapu"], 10)
        guard one.ok, !one.out.isEmpty else { return false }
        let c = run(["cherry", base, one.out], 30)
        return c.ok && c.out.hasPrefix("-")
    }
}
