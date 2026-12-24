import AppKit
import SwiftUI
import UserNotifications

struct PendingClean: Identifiable {
    let id = UUID()
    let categoryID: String?
    let title: String
    let groups: [(title: String, items: [CleanItem])]
    /// Jika ada, hanya item ini dibersihkan, bukan semua yang ditanda.
    var only: Set<UUID>?

    var count: Int { groups.reduce(0) { $0 + $1.items.count } }
    var items: [CleanItem] { groups.flatMap { $0.items } }
    var total: Int64 { items.reduce(0) { $0 + $1.size } }
    func trashed(_ toTrash: Bool) -> Int64 { items.filter { !$0.isTrash && $0.action.goesToTrash(toTrash) }.reduce(0) { $0 + $1.size } }
}

@MainActor
final class AppState: ObservableObject {
    @Published var categories: [CleanCategory] = Catalog.blank()
    @Published var selection: Selection = .overview
    @Published var scanning = false
    @Published var scanDone = 0
    @Published var scanTotal = 0
    @Published var scanPending: [String] = []
    @Published var scanStart: Date?
    @Published var hasScanned = false
    @Published var lastScan: Date?
    @Published var cleaning = false
    @Published var cleanProgress: Double = 0
    @Published var cleanLabel = ""
    @Published var lastFreed: Int64?
    @Published var lastTrashed: Int64 = 0
    @Published var cancelRequested = false
    @Published var errors: [String] = []
    @Published var showErrors = false
    @Published var pending: PendingClean?
    @Published var diskTotal: Int64 = 0
    @Published var diskFree: Int64 = 0
    @Published var update: UpdateInfo?

    var skipIDs: Set<String> = []
    private var timer: Timer?

    init() {
        refreshDisk()
        loadCache()
    }

    var theme: Theme {
        switch selection {
        case .overview, .settings, .history: return .overview
        case .worktrees: return .worktrees
        case .builds: return .builds
        case .dev: return .dev
        case .simulators: return .sims
        case .category(let id): return categories.first { $0.id == id }?.theme ?? .overview
        }
    }

    var usedFraction: Double {
        diskTotal > 0 ? Double(diskTotal - diskFree) / Double(diskTotal) : 0
    }

    var scanFraction: Double { scanTotal > 0 ? Double(scanDone) / Double(scanTotal) : 0 }

    var totalFound: Int64 { categories.reduce(0) { $0 + $1.total } }
    var totalSafe: Int64 { categories.reduce(0) { $0 + $1.safeTotal } }
    /// Selamat tetapi sengaja tak dipilih automatik, jadi butang Clean boleh lebih kecil daripada jumlah selamat.
    var safeUnselected: Int64 {
        categories.flatMap { $0.items }.filter { $0.safety == .safe && !$0.selected }.reduce(0) { $0 + $1.size }
    }
    var totalReview: Int64 { totalFound - totalSafe }
    var biggest: CleanCategory? { categories.max { $0.total < $1.total }.flatMap { $0.total > 0 ? $0 : nil } }
    var diskLevel: DiskAlert.Level { diskTotal > 0 ? DiskAlert.level(free: diskFree, lowGB: Prefs.lowDiskGB) : .ok }
    var trashItem: CleanItem? { categories.first { $0.id == "system" }?.items.first { $0.isTrash } }
    var totalSelected: Int64 { categories.reduce(0) { $0 + $1.selectedSize } }
    var selectedCount: Int { categories.reduce(0) { $0 + $1.selectedItems.count } }
    var scannedCount: Int { categories.filter { $0.scanned }.count }

    func refreshDisk() {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            diskTotal = Int64(v.volumeTotalCapacity ?? 0)
            diskFree = v.volumeAvailableCapacityForImportantUsage ?? 0
        }
    }

    // MARK: cache

    /// Papar hasil imbasan terakhir serta-merta, supaya tak perlu tunggu imbasan baru.
    func loadCache() {
        guard let snap = Store.load(ScanSnapshot.self, "scan-cache.json") else { return }
        let fm = FileManager.default
        for i in categories.indices {
            guard let items = snap.items[categories[i].id] else { continue }
            // Buang item yang sudah tiada di cakera sejak imbasan terakhir.
            categories[i].items = Exclusions.filter(items).filter { fm.fileExists(atPath: $0.path) }
            categories[i].scanned = true
        }
        hasScanned = true
        lastScan = snap.date
    }

    func saveCache() {
        guard skipIDs.isEmpty else { return }
        var dict = [String: [CleanItem]]()
        for c in categories where c.scanned { dict[c.id] = c.items }
        Store.save(ScanSnapshot(date: lastScan ?? Date(), items: dict), "scan-cache.json")
    }

    var cacheAge: TimeInterval? { lastScan.map { Date().timeIntervalSince($0) } }

    /// Dipanggil bila app dibuka: imbas senyap di latar jika data lebih 30 minit.
    func autoRefresh() {
        if let age = cacheAge, age < 1800 { return }
        scan(background: true)
    }

    // MARK: scan

    func scan(background: Bool = false, completion: ((Int64) -> Void)? = nil) {
        guard !scanning, !cleaning else { return }
        scanning = true
        if !background { lastFreed = nil }
        if !hasScanned {
            for i in categories.indices {
                categories[i].items = []
                categories[i].scanned = false
            }
        }
        let ids = categories.map { $0.id }
        let skip = skipIDs
        scanDone = 0
        scanTotal = ids.filter { !skip.contains($0) }.count
        scanPending = categories.filter { !skip.contains($0.id) }.map { $0.title }
        scanStart = Date()
        let qos: DispatchQoS.QoSClass = background ? .utility : .userInitiated
        // Scan manual kira semula semuanya: folder mungkin dah dibersihkan di luar HSapu.
        Scanner.sizeMaxAge = background ? 3 * 3600 : 60
        Task {
            await withTaskGroup(of: (String, [CleanItem]).self) { group in
                for id in ids {
                    group.addTask {
                        if skip.contains(id) { return (id, []) }
                        return await withCheckedContinuation { cont in
                            DispatchQueue.global(qos: qos).async {
                                cont.resume(returning: (id, Scanner.scan(id)))
                            }
                        }
                    }
                }
                for await (id, found) in group {
                    guard let i = self.categories.firstIndex(where: { $0.id == id }) else { continue }
                    if !skip.contains(id) {
                        self.scanDone += 1
                        let title = self.categories[i].title
                        self.scanPending.removeAll { $0 == title }
                    }
                    // Kekalkan pilihan pengguna untuk item yang sama.
                    var chosen = [String: Bool]()
                    for it in self.categories[i].items { chosen[it.key] = it.selected }
                    var items = Exclusions.filter(found)
                    for j in items.indices {
                        if let s = chosen[items[j].key] { items[j].selected = s && items[j].safety != .locked }
                    }
                    withAnimation(.easeOut(duration: 0.25)) {
                        self.categories[i].items = items
                        self.categories[i].scanned = true
                    }
                }
            }
            Dedupe.apply(&self.categories)
            self.scanning = false
            self.scanPending = []
            self.hasScanned = true
            self.lastScan = Date()
            self.refreshDisk()
            self.saveCache()
            completion?(self.totalFound)
        }
    }

    // MARK: selection

    func toggle(_ categoryID: String, _ itemID: UUID) {
        guard let c = categories.firstIndex(where: { $0.id == categoryID }),
              let i = categories[c].items.firstIndex(where: { $0.id == itemID }),
              categories[c].items[i].safety != .locked else { return }
        categories[c].items[i].selected.toggle()
    }

    func select(_ categoryID: String, where pred: (CleanItem) -> Bool) {
        guard let c = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        for i in categories[c].items.indices {
            let it = categories[c].items[i]
            categories[c].items[i].selected = it.safety != .locked && pred(it)
        }
    }

    /// Tambah ke senarai jangan sentuh dan keluarkan dari senarai semasa.
    func exclude(_ item: CleanItem) {
        // Item sesi menghimpunkan beberapa folder projek; kecualikan setiap satu.
        if case .idle(let paths, _) = item.action, item.path.contains("/.claude/projects/") {
            Set(paths.map { ($0 as NSString).deletingLastPathComponent }).forEach(Exclusions.add)
        } else {
            Exclusions.add(item.path)
        }
        for c in categories.indices {
            categories[c].items.removeAll { Exclusions.isExcluded($0.path) }
        }
        saveCache()
    }

    // MARK: clean

    /// Buka lembaran pratonton. Pembersihan hanya bermula selepas pengguna sahkan.
    func requestClean(categoryID: String?) {
        guard !cleaning, !scanning else { return }
        var groups = [(title: String, items: [CleanItem])]()
        for c in categories where categoryID == nil || c.id == categoryID {
            let sel = c.selectedItems
            if !sel.isEmpty { groups.append((c.title, sel)) }
        }
        guard !groups.isEmpty else { return }
        let title = categoryID.flatMap { id in categories.first { $0.id == id }?.title } ?? "Semua kategori"
        pending = PendingClean(categoryID: categoryID, title: title, groups: groups)
    }

    /// Trash dikira semula dahulu, sebab isinya berubah selepas scan.
    func requestEmptyTrash() {
        guard !cleaning, !scanning else { return }
        Task.detached(priority: .userInitiated) {
            let path = Scanner.home + "/.Trash"
            let size = Scanner.size(path)
            await MainActor.run {
                guard let c = self.categories.firstIndex(where: { $0.id == "system" }) else { return }
                let old = self.categories[c].items.first { $0.isTrash }
                var it = old ?? CleanItem(name: "Trash", path: path, detail: "Kosongkan terus, tak boleh dipulihkan", size: size,
                                          safety: .review, action: .deleteContents, selected: false)
                it.size = size
                self.categories[c].items.removeAll { $0.isTrash }
                self.categories[c].items.insert(it, at: 0)
                self.pending = PendingClean(categoryID: "system", title: "Trash", groups: [("Trash", [it])], only: [it.id])
            }
        }
    }

    func clean(categoryID: String?, toTrash: Bool = false, only: Set<UUID>? = nil) {
        guard !cleaning, !scanning else { return }
        var work = [(cat: String, item: CleanItem)]()
        for c in categories where categoryID == nil || c.id == categoryID {
            for it in c.items where it.safety != .locked && (only.map { $0.contains(it.id) } ?? it.selected) { work.append((c.id, it)) }
        }
        guard !work.isEmpty else { return }
        cleaning = true
        cleanProgress = 0
        cancelRequested = false
        errors = []
        Task {
            var freed: Int64 = 0
            var trashed: Int64 = 0
            var done = 0
            var record = [HistoryItem]()
            let titles = Dictionary(uniqueKeysWithValues: self.categories.map { ($0.id, $0.title) })
            for (n, w) in work.enumerated() {
                if self.cancelRequested { break }
                self.cleanLabel = "\(n + 1)/\(work.count) · " + tr(w.item.name)
                let res: CleanResult = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: Cleaner.run(w.item, toTrash: toTrash))
                    }
                }
                if let err = res.error { self.errors.append(err) }
                if res.error == nil || res.removed > 0 {
                    if !w.item.isTrash && w.item.action.goesToTrash(toTrash) { trashed += res.removed } else { freed += res.removed }
                    done += 1
                    record.append(HistoryItem(name: w.item.name, category: titles[w.cat] ?? w.cat,
                                              how: actionLabel(w.item, trash: toTrash), size: res.removed))
                }
                if res.error == nil {
                    if let c = self.categories.firstIndex(where: { $0.id == w.cat }) {
                        self.categories[c].items.removeAll { $0.id == w.item.id }
                    }
                }
                self.cleanProgress = Double(n + 1) / Double(work.count)
            }
            self.cleaning = false
            self.lastFreed = freed
            self.lastTrashed = trashed
            self.refreshDisk()
            self.showErrors = !self.errors.isEmpty
            self.saveCache()
            History.record(freed: freed, count: done, note: freed == 0 && trashed > 0 ? "Cleaner (ke Trash)" : "Cleaner", items: record, trashed: trashed)
        }
    }

    // MARK: pemantauan latar belakang

    func startMonitor() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        if Notifier.available {
            UNUserNotificationCenter.current().delegate = NotificationRouter.shared
            NotificationRouter.shared.open = { [weak self] id in
                guard let self else { return }
                self.selection = self.categories.contains { $0.id == id } ? .category(id) : .overview
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            }
            if Prefs.lowDiskAlert { Notifier.requestAuth { _ in } }
        }
        tick()
        checkUpdatesIfDue()
    }

    func tick() {
        refreshDisk()
        let level = diskLevel
        if level == .ok { Prefs.lastLowDiskLevel = 0 }
        if Prefs.lowDiskAlert, diskTotal > 0,
           DiskAlert.shouldNotify(level, last: DiskAlert.Level(rawValue: Prefs.lastLowDiskLevel) ?? .ok, at: Prefs.lastLowDiskNotice) {
            Prefs.lastLowDiskNotice = Date()
            Prefs.lastLowDiskLevel = level.rawValue
            let body = biggest.map { "Tinggal \(fmt(diskFree)). Paling besar: \($0.title) (\(fmt($0.total)))." } ?? "Tinggal \(fmt(diskFree)). Buka HSapu untuk clean."
            Notifier.send(tr(level == .critical ? "Disk hampir penuh" : "Ruang cakera rendah"), tr(body), category: biggest?.id ?? "")
        }
        let days = Prefs.scanEveryDays
        if days > 0, !scanning, !cleaning,
           Prefs.lastAutoScan.map({ Date().timeIntervalSince($0) > Double(days) * 86400 }) ?? true {
            Prefs.lastAutoScan = Date()
            scan(background: true) { _ in
                let safe = self.totalSafe
                if safe > 0 { Notifier.send(tr("HSapu jumpa \(fmt(safe)) selamat dibuang"), tr("Buka HSapu untuk semak dan clean.")) }
            }
        }
    }

    // MARK: kemas kini

    func checkUpdatesIfDue() {
        guard Prefs.checkUpdates else { return }
        if let last = Prefs.lastUpdateCheck, Date().timeIntervalSince(last) < 86400 { return }
        checkUpdates()
    }

    func checkUpdates(completion: ((UpdateResult) -> Void)? = nil) {
        Task.detached(priority: .utility) {
            let r = Updater.check()
            await MainActor.run {
                Prefs.lastUpdateCheck = Date()
                if case .available(let info) = r { self.update = info } else { self.update = nil }
                completion?(r)
            }
        }
    }

    // MARK: debug snapshots

    func runShots(to dir: String, hub: HubState, sims: SimState) {
        skipIDs = ["big"]
        scan()
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self.scanning { self.snapshot(dir + "/0-scanning.png") }
            while self.scanning { try? await Task.sleep(nanoseconds: 300_000_000) }
            try? await Task.sleep(nanoseconds: 900_000_000)
            self.snapshot(dir + "/1-overview.png")
            // Untuk laman awam: langkau halaman yang menunjukkan nama projek sebenar.
            let publicOnly = ProcessInfo.processInfo.environment["HSAPU_PUBLIC_SHOTS"] != nil
            if !publicOnly { hub.refreshAll(); sims.refresh() }
            // Tunggu sehingga hub siap (had 150 saat).
            var waited = 0.0
            while !publicOnly && waited < 150 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                waited += 0.5
                let hubDone = !hub.loadingWT && !hub.loadingApps && !hub.worktrees.contains { $0.size == nil }
                if hubDone && !sims.loading && !sims.sizing { break }
            }
            let shots: [(Selection, String)] = [(.worktrees, "worktrees"), (.builds, "builds"), (.dev, "dev"),
                                                (.simulators, "simulators"), (.settings, "settings")]
            for (n, s) in shots.enumerated() where !publicOnly {
                self.selection = s.0
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.snapshot(dir + "/\(n + 2)-\(s.1).png")
            }
            for id in ["ai", "build", "docker", "home"] where !publicOnly {
                self.selection = .category(id)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.snapshot(dir + "/9-\(id).png")
            }
            // Halaman AI tools dengan projek contoh, supaya screenshot awam tak menunjukkan nama projek sebenar.
            if let c = self.categories.firstIndex(where: { $0.id == "ai" }) {
                let day = { (d: Double) in Date().addingTimeInterval(-d * 86400) }
                let gb = 1_000_000_000.0
                func sample(_ name: String, _ detail: String, _ size: Double, _ s: Safety, _ kind: String, _ used: Double, _ on: Bool = false) -> CleanItem {
                    CleanItem(name: name, path: "/contoh/" + name, detail: detail, size: Int64(size * gb), safety: s,
                              action: detail.hasSuffix("ke Trash") ? .idle(paths: [], trash: true) : .delete, selected: on,
                              kind: kind, added: day(used + 60), lastUsed: day(used))
                }
                let chat = " sesi · chat ini tak boleh disambung lagi · dialih ke Trash"
                let real = self.categories[c].items
                self.categories[c].items = [
                    sample("Sesi Claude: web-shop · 31–90 hari", "46" + chat, 8.4, .review, "Sesi Claude", 41, true),
                    sample("Sesi Codex · lebih 90 hari", "88" + chat, 6.2, .review, "Sesi Codex", 97, true),
                    sample("Fail sementara Claude · lebih 7 hari", "64 folder · Scratchpad sesi lama, tak digunakan lagi", 5.1, .safe, "Fail sementara", 12, true),
                    sample("Sesi Claude: mobile-app · 8–30 hari", "29" + chat, 3.7, .review, "Sesi Claude", 14),
                    sample("Sesi Claude: api-server · 1–7 hari", "11" + chat, 1.3, .review, "Sesi Claude", 3),
                    sample("App Claude: Cache", "Cache app, dibina semula", 0.6, .safe, "Cache", 0, true),
                    sample("Sesi Claude · aktif", "4 sesi sedang dibuka atau digunakan dalam 24 jam, tak disentuh", 2.2, .locked, "Sesi Claude", 0),
                    sample("Pangkalan data Codex: thread_history_1.sqlite", "Codex rosak jika fail ini dibuang, tak disentuh", 1.9, .locked, "Data", 0),
                ]
                self.selection = .category("ai")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.snapshot(dir + "/public-ai.png")
                self.requestClean(categoryID: "ai")
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self.snapshot(dir + "/public-preview.png")
                self.pending = nil
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.categories[c].items = real
            }
            self.selection = .category("downloads")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.snapshot(dir + "/9-downloads.png")
            self.selection = .category("worktree")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.snapshot(dir + "/9b-worktree.png")
            // Halaman sejarah dengan data contoh dalam folder sementara, supaya data sebenar tak disentuh.
            let demo = NSTemporaryDirectory() + "sapu-demo-" + UUID().uuidString
            try? FileManager.default.createDirectory(atPath: demo, withIntermediateDirectories: true)
            AppSupport.override = demo
            var fake = [HistoryEntry]()
            let cal = Calendar.current
            let names = [("DerivedData", "Xcode", 6_200_000_000), ("Cache Gradle", "Cache developer", 3_100_000_000),
                         ("mobile-app/fix-login", "Worktree git", 1_400_000_000), ("Data iPhone 17 Pro", "Simulator", 5_000_000_000)]
            for back in [0, 0, 1, 3, 4, 7, 9, 12, 15, 21] {
                let t = cal.date(byAdding: .day, value: -back, to: Date())!.addingTimeInterval(Double(-back * 997 % 7200))
                let items = names.prefix(2 + back % 3).map { HistoryItem(name: $0.0, category: $0.1, how: "Dipadam terus", size: Int64($0.2) / Int64(1 + back % 2)) }
                fake.append(HistoryEntry(date: t, freed: items.reduce(0) { $0 + $1.size }, count: items.count, note: "Cleaner", items: items))
            }
            fake.append(HistoryEntry(date: Date().addingTimeInterval(-86400 * 30), freed: 2_000_000_000, count: 1, note: "Worktree", items: nil))
            Store.save(fake, "history.json")
            self.selection = .history
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            self.snapshot(dir + "/8-history.png")
            AppSupport.override = nil
            try? FileManager.default.removeItem(atPath: demo)
            if let c = self.categories.first(where: { !$0.selectedItems.isEmpty }) {
                self.selection = .category(c.id)
                self.requestClean(categoryID: c.id)
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self.snapshot(dir + "/7-preview.png")
                self.pending = nil
            }
            exit(0)
        }
    }

    func snapshot(_ path: String) {
        // Lembaran (sheet) ialah tetingkap berasingan; ambil tetingkap paling atas yang kelihatan.
        let wins = NSApp.windows.filter { $0.isVisible && $0.contentView != nil }
        guard let w = wins.last(where: { $0.isSheet }) ?? wins.first(where: { $0.isVisible }), let v = w.contentView,
              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
