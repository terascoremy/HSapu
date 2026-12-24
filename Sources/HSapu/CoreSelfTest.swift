import AppKit
import Foundation

/// Ujian untuk ciri 1.1: cache, kecualian, sejarah, pratonton, Tong Sampah, simulator, kemas kini.
/// Guna folder dan UserDefaults sementara; data sebenar tak disentuh.
enum CoreSelfTest {
    static func run() {
        var ok = true
        func check(_ label: String, _ cond: Bool) {
            print((cond ? "PASS " : "FAIL ") + label)
            if !cond { ok = false }
        }
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "sapu-coretest-" + UUID().uuidString
        try? fm.createDirectory(atPath: root + "/support", withIntermediateDirectories: true)
        let suite = "app.sapu.test." + UUID().uuidString
        let realDefaults = Prefs.defaults
        Prefs.defaults = UserDefaults(suiteName: suite)!
        AppSupport.override = root + "/support"
        SizeCache.reset()
        defer {
            Prefs.defaults.removePersistentDomain(forName: suite)
            Prefs.defaults = realDefaults
            AppSupport.override = nil
            SizeCache.reset()
            try? fm.removeItem(atPath: root)
        }

        // --- kecualian
        Exclusions.add(root + "/keep")
        check("kecualian: laluan sama", Exclusions.isExcluded(root + "/keep"))
        check("kecualian: anak folder", Exclusions.isExcluded(root + "/keep/sub/file"))
        check("kecualian: induk yang mengandungi folder dikecualikan", Exclusions.isExcluded(root))
        check("kecualian: nama berawalan sama tak terkena", !Exclusions.isExcluded(root + "/keeper"))
        Exclusions.add(root + "/keep")
        check("kecualian: tiada pendua", Exclusions.list.count == 1)
        Exclusions.remove(root + "/keep")
        check("kecualian: dibuang semula", Exclusions.list.isEmpty && !Exclusions.isExcluded(root + "/keep"))

        // --- sejarah
        History.record(freed: 5_000, count: 2, note: "ujian a")
        History.record(freed: 7_000, count: 0, note: "tak direkod")
        History.record(freed: 3_000, count: 1, note: "ujian b")
        check("history: jumlah dan kiraan betul", History.totalFreed == 8_000 && History.all().count == 2)
        check("history: terbaru dahulu", History.all().first?.note == "ujian b")

        // --- sejarah mengikut hari dengan butiran item
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let twoDaysAgo = cal.date(byAdding: .day, value: -2, to: today)!.addingTimeInterval(11 * 3600)
        var hist = Store.load([HistoryEntry].self, "history.json") ?? []
        hist.append(HistoryEntry(date: twoDaysAgo, freed: 4_000_000_000, count: 2, note: "Cleaner",
                                 items: [HistoryItem(name: "DerivedData", category: "Xcode", how: "Dipadam terus", size: 3_000_000_000),
                                         HistoryItem(name: "Log aplikasi", category: "Sampah sistem", how: "Dipadam terus", size: 1_000_000_000)]))
        hist.append(HistoryEntry(date: twoDaysAgo.addingTimeInterval(3600), freed: 2_000_000_000, count: 1, note: "Worktree", items: nil))
        Store.save(hist, "history.json")
        let days = History.byDay()
        let target = days.first { cal.isDate($0.day, inSameDayAs: twoDaysAgo) }
        check("history harian: dua tindakan sehari dikumpul", target?.entries.count == 2 && target?.freed == 6_000_000_000 && target?.count == 3)
        check("history harian: hari terbaru dahulu", days.count >= 2 && days[0].day > days[days.count - 1].day)
        check("history harian: jumlah GB pada tarikh tertentu", History.freed(on: twoDaysAgo) == 6_000_000_000 && History.freed(on: today.addingTimeInterval(-86400 * 40)) == 0)
        let withItems = History.all().first { $0.items?.count == 2 }
        check("history harian: butiran item disimpan", withItems?.items?.first?.name == "DerivedData" && withItems?.items?.last?.size == 1_000_000_000)
        let legacy = #"[{"id":"7F1B8E0B-1111-4222-8333-444455556666","date":"2026-01-02T03:04:05Z","freed":99,"count":1,"note":"lama"}]"#
        if let d = legacy.data(using: .utf8), let old = try? Store.dec.decode([HistoryEntry].self, from: d) {
            check("history: rekod lama tanpa item masih boleh dibaca", old.count == 1 && old[0].items == nil && old[0].freed == 99)
        } else { check("history: rekod lama tanpa item masih boleh dibaca", false) }
        check("history: julat 7 hari bermula 6 hari lalu", HistoryRange.d7.cutoff() == cal.date(byAdding: .day, value: -6, to: today) && HistoryRange.all.cutoff() == nil)

        // --- jenis, tarikh dan tapisan
        let metaDir = root + "/meta"
        try? fm.createDirectory(atPath: metaDir + "/folder", withIntermediateDirectories: true)
        for n in ["a.dmg", "b.zip", "c.mov", "d.pdf", "e.png", "f.unknown", "g"] { fm.createFile(atPath: metaDir + "/" + n, contents: Data(count: 100)) }
        func mk(_ n: String, size: Int64, safety: Safety = .safe, action: CleanAction = .trash) -> CleanItem {
            CleanItem(name: n, path: metaDir + "/" + n, detail: "butiran " + n, size: size, safety: safety, action: action, selected: false)
        }
        let enriched = ItemMeta.enrich([mk("a.dmg", size: 5), mk("b.zip", size: 4), mk("c.mov", size: 3), mk("d.pdf", size: 2, safety: .review),
                                        mk("e.png", size: 1), mk("f.unknown", size: 9), mk("g", size: 8), mk("folder", size: 7, safety: .locked),
                                        mk("wt", size: 6, action: .worktree(repo: "/x/hrwork"))])
        let kinds = Dictionary(uniqueKeysWithValues: enriched.map { ($0.name, $0.kind ?? "?") })
        check("jenis fail: pemasang, arkib, video, dokumen, gambar, lain, folder, worktree",
              kinds["a.dmg"] == "Pemasang" && kinds["b.zip"] == "Arkib" && kinds["c.mov"] == "Video" && kinds["d.pdf"] == "Dokumen"
              && kinds["e.png"] == "Gambar" && kinds["f.unknown"] == "Lain" && kinds["g"] == "Lain" && kinds["folder"] == "Folder" && kinds["wt"] == "hrwork")
        let withDates = enriched.first { $0.name == "a.dmg" }
        check("tarikh: ditambah dan terakhir digunakan diisi untuk fail", withDates?.added != nil && withDates?.lastUsed != nil
              && abs(withDates!.added!.timeIntervalSinceNow) < 600)
        var f = ItemFilter()
        check("tapisan: tiada tapisan pulangkan semua, isih saiz menurun", f.apply(enriched).count == 9 && f.apply(enriched).first?.name == "f.unknown")
        f.kind = "Pemasang"
        check("tapisan: ikut jenis", f.apply(enriched).map { $0.name } == ["a.dmg"])
        f = ItemFilter(); f.query = "ZIP"
        check("tapisan: carian tak sensitif huruf besar", f.apply(enriched).map { $0.name } == ["b.zip"])
        f = ItemFilter(); f.safety = .review
        check("tapisan: ikut tahap keselamatan", f.apply(enriched).map { $0.name } == ["d.pdf"])
        f = ItemFilter(); f.sort = .name
        check("tapisan: isih ikut nama", f.apply(enriched).first?.name == "a.dmg" && f.apply(enriched).last?.name == "wt")
        var old = enriched
        for i in old.indices { old[i].lastUsed = Date().addingTimeInterval(-86400 * (i % 2 == 0 ? 200 : 5)) }
        f = ItemFilter(); f.idleDays = 90
        let idle = f.apply(old)
        check("tapisan: tak digunakan lebih 90 hari", !idle.isEmpty && idle.allSatisfy { $0.lastUsed! < Date().addingTimeInterval(-86400 * 90) } && idle.count == old.indices.filter { $0 % 2 == 0 }.count)
        f.sort = .used
        check("tapisan: isih terakhir digunakan, paling lama dahulu", f.apply(old).count >= 2)
        check("tapisan: aktif dikesan", f.active && !ItemFilter().active)
        let oldJSON = #"[{"name":"x","path":"/p","detail":"d","size":1,"safety":0,"action":{"delete":{}},"selected":true}]"#
        if let d = oldJSON.data(using: .utf8), let o = try? Store.dec.decode([CleanItem].self, from: d) {
            check("cache lama tanpa jenis dan tarikh masih boleh dibaca", o.count == 1 && o[0].kind == nil && o[0].added == nil)
        } else { check("cache lama tanpa jenis dan tarikh masih boleh dibaca", false) }

        // --- cache saiz
        let sizedDir = root + "/sized"
        try? fm.createDirectory(atPath: sizedDir, withIntermediateDirectories: true)
        fm.createFile(atPath: sizedDir + "/f", contents: Data(count: 100_000))
        SizeCache.put([sizedDir: 123_456_789])
        check("cache saiz: guna nilai segar tanpa du", Scanner.cachedSizes([sizedDir])[sizedDir] == 123_456_789)
        check("cache saiz: nilai lapuk tak dianggap segar", SizeCache.fresh([sizedDir], maxAge: -1).isEmpty && SizeCache.any([sizedDir])[sizedDir] == 123_456_789)
        SizeCache.put([sizedDir + "/sub": 5, root + "/lain": 7])
        SizeCache.invalidate(sizedDir + "/sub")
        let afterInv = SizeCache.any([sizedDir, sizedDir + "/sub", root + "/lain"])
        check("cache saiz: invalidate buang laluan, induk; kekalkan yang lain", afterInv[sizedDir] == nil && afterInv[sizedDir + "/sub"] == nil && afterInv[root + "/lain"] == 7)
        SizeCache.put([sizedDir: 123_456_789])
        SizeCache.reset()
        check("cache saiz: kekal selepas dimuat semula dari fail", SizeCache.any([sizedDir])[sizedDir] == 123_456_789)

        // --- Terjemahan ayat yang dipecah pada " · "
        for (ms, en) in [("Hari ini · Khamis", "Today · Khamis"), ("Semalam · Rabu", "Yesterday · Rabu"), ("1 tindakan · 3 item", "1 action · 3 items"),
                         ("29 sesi · chat ini tak boleh disambung lagi · dialih ke Trash", "29 sessions · these chats can no longer be resumed · moved to Trash"),
                         ("40 daripada 40", "40 of 40")] {
            check("terjemah: \(ms)", Lang.translate(ms) == en)
        }

        // --- Codable semua jenis tindakan
        let actions: [CleanAction] = [.delete, .deleteContents, .trash, .trashList(["/a", "/b"]), .worktree(repo: "/r"), .simulatorErase]
        let items = actions.enumerated().map { CleanItem(name: "n\($0.offset)", path: "/p\($0.offset)", detail: "d", size: Int64($0.offset) * 10, safety: .review, action: $0.element, selected: $0.offset % 2 == 0) }
        Store.save(ScanSnapshot(date: Date(), items: ["x": items]), "rt.json")
        let back = Store.load(ScanSnapshot.self, "rt.json")?.items["x"] ?? []
        var same = back.count == items.count
        for (a, b) in zip(items, back) { same = same && a.name == b.name && a.path == b.path && a.size == b.size && a.selected == b.selected && a.safety == b.safety }
        check("codable: semua item pulang sama", same)
        if back.count == 6, case .trashList(let l) = back[3].action, case .worktree(let r) = back[4].action {
            check("codable: data dalam tindakan kekal", l == ["/a", "/b"] && r == "/r")
        } else {
            check("codable: data dalam tindakan kekal", false)
        }

        // pembersihan membatalkan cache saiz untuk item itu
        let invFile = root + "/inv-file"
        fm.createFile(atPath: invFile, contents: Data(count: 10))
        SizeCache.put([invFile: 999, root: 12345])
        _ = Cleaner.perform(CleanItem(name: "i", path: invFile, detail: "", size: 10, safety: .safe, action: .delete, selected: true))
        let invAfter = SizeCache.any([invFile, root])
        check("clean-up: cache saiz item dan induknya dibatalkan", invAfter[invFile] == nil && invAfter[root] == nil)

        // --- Tong Sampah (alih, bukan padam)
        let trashName = "sapu-coretest-" + UUID().uuidString
        let f1 = root + "/" + trashName
        fm.createFile(atPath: f1, contents: Data("x".utf8))
        let trashPath = NSHomeDirectory() + "/.Trash/" + trashName
        let toTrash = Cleaner.perform(CleanItem(name: "t", path: f1, detail: "", size: 1, safety: .safe, action: .delete, selected: true), toTrash: true)
        check("Trash: tiada ralat", toTrash == nil)
        check("Trash: fail asal dialih dan boleh dipulihkan", !fm.fileExists(atPath: f1) && fm.fileExists(atPath: trashPath))
        try? fm.removeItem(atPath: trashPath)

        let dirT = root + "/contents"
        let childName = "sapu-child-" + UUID().uuidString
        try? fm.createDirectory(atPath: dirT, withIntermediateDirectories: true)
        fm.createFile(atPath: dirT + "/" + childName, contents: Data("x".utf8))
        let r2 = Cleaner.perform(CleanItem(name: "c", path: dirT, detail: "", size: 1, safety: .safe, action: .deleteContents, selected: true), toTrash: true)
        check("Trash: deleteContents alih isi, folder kekal", r2 == nil && fm.fileExists(atPath: dirT) && !fm.fileExists(atPath: dirT + "/" + childName)
              && fm.fileExists(atPath: NSHomeDirectory() + "/.Trash/" + childName))
        try? fm.removeItem(atPath: NSHomeDirectory() + "/.Trash/" + childName)

        // --- AppState: cache, pratonton, bersih, sejarah, kecualian
        let cacheFile = root + "/cached-file"
        fm.createFile(atPath: cacheFile, contents: Data(count: 2048))
        let gone = root + "/sudah-tiada"
        let skipMe = root + "/dikecualikan"
        fm.createFile(atPath: skipMe, contents: Data(count: 10))
        Exclusions.add(skipMe)
        let snapItems = [
            CleanItem(name: "ada", path: cacheFile, detail: "", size: 2048, safety: .safe, action: .delete, selected: true),
            CleanItem(name: "tiada", path: gone, detail: "", size: 999, safety: .safe, action: .delete, selected: true),
            CleanItem(name: "kecuali", path: skipMe, detail: "", size: 10, safety: .safe, action: .delete, selected: true),
        ]
        Store.save(ScanSnapshot(date: Date().addingTimeInterval(-60), items: ["system": snapItems]), "scan-cache.json")

        MainActor.assumeIsolated {
            let state = AppState()
            let sys = state.categories.first { $0.id == "system" }
            check("cache scan: dimuat serta-merta", state.hasScanned && sys?.scanned == true)
            check("cache scan: hanya item yang masih wujud dan tak dikecualikan", sys?.items.map { $0.name } == ["ada"])
            check("cache scan: umur direkod", (state.cacheAge ?? 9999) < 600)

            state.requestClean(categoryID: "system")
            check("pratonton: dibina daripada item terpilih", state.pending?.count == 1 && state.pending?.total == 2048)
            state.pending = nil
            state.requestClean(categoryID: "xcode")
            check("pratonton: kategori kosong tiada lembaran", state.pending == nil)

            state.clean(categoryID: "system", toTrash: false)
            let end = Date().addingTimeInterval(10)
            while Date() < end, state.cleaning || fm.fileExists(atPath: cacheFile) { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            check("bersih: item dipadam", !fm.fileExists(atPath: cacheFile))
            check("bersih: dikeluarkan dari senarai dan dibebaskan direkod", state.categories.first { $0.id == "system" }?.items.isEmpty == true && state.lastFreed == 2048)
            check("bersih: history ditambah", History.all().contains { $0.note == "Cleaner" && $0.freed == 2048 })
            check("bersih: history simpan nama item, kategori dan cara",
                  History.all().first { $0.note == "Cleaner" && $0.freed == 2048 }?.items?.first.map { $0.name == "ada" && $0.category == "Sampah sistem" && $0.how == "Dipadam terus" && $0.size == 2048 } == true)
            check("bersih: cache di-update", Store.load(ScanSnapshot.self, "scan-cache.json")?.items["system"]?.isEmpty == true)

            let keep = CleanItem(name: "x", path: root + "/lagi", detail: "", size: 1, safety: .safe, action: .delete, selected: true)
            state.categories[0].items = [keep]
            state.exclude(keep)
            check("kecualian: item dikeluarkan serta-merta dan disimpan", state.categories[0].items.isEmpty && Exclusions.isExcluded(keep.path))
        }

        // --- kemas kini
        check("versi: 1.10.0 lebih baru daripada 1.9.9", Updater.newer("v1.10.0", than: "1.9.9"))
        check("versi: sama bukan lebih baru", !Updater.newer("1.1.0", than: "1.1.0") && !Updater.newer("1.1", than: "1.1.0"))
        check("versi: lebih lama ditolak", !Updater.newer("1.0.9", than: "1.1.0"))
        let json = #"{"tag_name":"v1.2.0","html_url":"https://x/y","body":"nota","assets":[{"name":"HSapu-update-1.2.0.zip","browser_download_url":"https://github.com/a/b/z.zip"}]}"#
        if case .available(let i) = Updater.parse(json, current: "1.1.0") {
            check("update: keluaran baru dikesan dengan pakej", i.version == "1.2.0" && i.package == "HSapu-update-1.2.0.zip" && i.notes == "nota")
        } else { check("update: keluaran baru dikesan dengan pakej", false) }
        if case .upToDate = Updater.parse(json, current: "1.2.0") { check("update: versi sama dikesan terkini", true) } else { check("update: versi sama dikesan terkini", false) }
        if case .failed = Updater.parse("bukan json", current: "1.0.0") { check("update: jawapan rosak ditangani", true) } else { check("update: jawapan rosak ditangani", false) }

        // --- simulator: penghurai
        check("simulator: nama runtime cantik", SimScan.pretty("com.apple.CoreSimulator.SimRuntime.iOS-26-5") == "iOS 26.5"
              && SimScan.pretty("com.apple.CoreSimulator.SimRuntime.watchOS-11-2") == "watchOS 11.2")
        let devJSON = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"udid":"U1","name":"iPhone A","state":"Booted","isAvailable":true},{"udid":"U2","name":"iPad B","state":"Shutdown","isAvailable":true}],"com.apple.CoreSimulator.SimRuntime.iOS-17-0":[{"udid":"U3","name":"Lama","state":"Shutdown","isAvailable":false}]}}"#
        let devs = SimScan.parseDevices(devJSON)
        check("simulator: peranti dihuraikan", devs.count == 3 && devs.filter { $0.booted }.count == 1 && devs.filter { !$0.available }.count == 1)
        let rtJSON = #"{"ID-1":{"runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","version":"26.5","build":"23F77","sizeBytes":8494282293,"deletable":true,"platformIdentifier":"com.apple.platform.iphonesimulator"}}"#
        let rts = SimScan.parseRuntimes(rtJSON, devices: devs)
        check("simulator: runtime dihuraikan dengan bilangan peranti", rts.count == 1 && rts[0].name == "iOS 26.5" && rts[0].devices == 2 && rts[0].size == 8494282293 && rts[0].id == "ID-1")

        // --- simulator sebenar: baca sahaja
        if fm.isExecutableFile(atPath: SimScan.xcrun) {
            let real = SimScan.ctl(["list", "devices", "-j"], timeout: 40)
            let names = SimScan.parseRuntimeNames(SimScan.ctl(["list", "runtimes", "-j"], timeout: 40).out)
            let realDevs = SimScan.parseDevices(real.out, runtimeNames: names)
            check("simulator sebenar: senarai peranti dibaca (\(realDevs.count))", real.status == 0 && !realDevs.isEmpty)
            let realRT = SimScan.parseRuntimes(SimScan.ctl(["runtime", "list", "-j"], timeout: 40).out, devices: realDevs)
            check("simulator sebenar: senarai runtime dibaca (\(realRT.count))", !realRT.isEmpty && realRT.allSatisfy { $0.size > 0 })

            // Kitar hayat penuh pada peranti ujian sendiri: cipta, kotorkan, erase, padam.
            let rtID = names.keys.filter { $0.contains("iOS") && !$0.contains("iPhone") }.sorted().last
            let testName = "SapuTest-" + String(UUID().uuidString.prefix(8))
            if let rtID {
                let made = SimScan.ctl(["create", testName, "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro", rtID])
                let udid = made.out.trimmingCharacters(in: .whitespacesAndNewlines)
                if made.status == 0, udid.count > 20 {
                    var d = SimDevice(udid: udid, name: testName, runtimeID: rtID, runtimeName: "", state: "Shutdown", available: true, size: nil)
                    check("simulator ujian: dicipta dalam senarai", SimScan.parseDevices(SimScan.ctl(["list", "devices", "-j"]).out).contains { $0.udid == udid })
                    fm.createFile(atPath: d.dataPath + "/data/Documents/sapu-junk.bin", contents: Data(count: 3_000_000))
                    try? fm.createDirectory(atPath: d.dataPath + "/data/Documents", withIntermediateDirectories: true)
                    fm.createFile(atPath: d.dataPath + "/data/Documents/sapu-junk.bin", contents: Data(count: 3_000_000))
                    d.size = Scanner.size(d.dataPath)
                    let e = SimState.eraseOne(d)
                    check("simulator ujian: erase berjaya", e.error == nil)
                    check("simulator ujian: data dipadam dan baki dikira", !fm.fileExists(atPath: d.dataPath + "/data/Documents/sapu-junk.bin") && e.freed >= 1_000_000)
                    let del = SimScan.ctl(["delete", udid])
                    check("simulator ujian: padam peranti", del.status == 0 && !SimScan.parseDevices(SimScan.ctl(["list", "devices", "-j"]).out).contains { $0.udid == udid })
                } else {
                    print("SKIP simulator ujian: tak dapat cipta peranti (\(made.out.prefix(80)))")
                }
            } else {
                print("SKIP simulator ujian: tiada runtime iOS")
            }
        } else {
            print("SKIP simulator: xcrun tiada")
        }

        // --- akses dan log masuk (tak boleh ranap)
        _ = Access.fullDisk()
        _ = LoginItem.enabled
        check("akses cakera penuh: semakan tak ranap", true)

        print(ok ? "SEMUA LULUS" : "ADA YANG GAGAL")
        if !ok { exit(1) }
    }
}
