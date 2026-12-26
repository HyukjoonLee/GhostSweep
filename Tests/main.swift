import Foundation

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("GhostSweepTests-\(UUID().uuidString)").path
let home = root + "/User"
let scanner = Scanner(home: home, global: root)
let apps = scanner.appRoots[0]
let agents = scanner.startupRoots[0]

func folder(_ path: String) throws {
    try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
}

func service(_ path: String, program: String) throws {
    let dict: [String: Any] = ["Label": "test", "ProgramArguments": [program]]
    let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    try data.write(to: URL(fileURLWithPath: path))
}

func mustFail(_ operation: () throws -> Void) {
    do {
        try operation()
        fatalError("Expected refusal")
    } catch {}
}

func exercise() throws {
    try folder(home + "/.Trash")
    try folder(apps)
    try folder(agents)
    let link = apps + "/Old.app"
    let destination = apps + "/Missing.app"
    try fm.createSymbolicLink(atPath: link, withDestinationPath: destination)
    let broken = scanner.inspect(link, section: .apps)!
    precondition(broken.action == .trash)
    let move = try scanner.moveToTrash(broken)
    precondition(FileState.read(link) == .absent)
    precondition(FileState.read(move.destination) == .link)
    try folder(link)
    mustFail { try move.restore() }
    try fm.removeItem(atPath: link)
    try move.restore()
    precondition(FileState.read(link) == .link)
    try folder(destination)
    mustFail { _ = try scanner.moveToTrash(broken) }
    precondition(scanner.inspect(link, section: .apps) == nil)

    let old = agents + "/old.plist"
    try fm.createSymbolicLink(atPath: old, withDestinationPath: apps + "/Gone.app/agent.plist")
    let oldItem = scanner.inspect(old, section: .login)!
    let moved = try scanner.moveToTrash(oldItem)
    try moved.restore()
    let plist = agents + "/database.plist"
    let tool = root + "/opt/homebrew/bin/test"
    try service(plist, program: tool)
    let missing = scanner.inspect(plist, section: .login)!
    try folder((tool as NSString).deletingLastPathComponent)
    try Data().write(to: URL(fileURLWithPath: tool))
    mustFail { _ = try scanner.moveToTrash(missing) }
    try service(plist, program: "/Volumes/Disconnected/Tool")
    precondition(scanner.inspect(plist, section: .login) == nil)

    // A missing executable can become reachable again when its external disk mounts.
    let external = apps + "/External.app"
    let offline = "/Volumes/Detached-" + UUID().uuidString + "/External.app"
    let program = external + "/Contents/MacOS/External"
    try service(plist, program: program)
    let beforeLink = scanner.inspect(plist, section: .login)!
    precondition(beforeLink.action == .trash)
    try fm.createSymbolicLink(atPath: external, withDestinationPath: offline)
    precondition(scanner.inspect(external, section: .apps) == nil)
    precondition(scanner.inspect(plist, section: .login) == nil)
    mustFail { _ = try scanner.moveToTrash(beforeLink) }
    precondition(FileState.read(plist) == .regular)
    let chained = apps + "/Chained.app"
    try fm.createSymbolicLink(atPath: chained, withDestinationPath: external)
    try service(plist, program: chained + "/Contents/MacOS/External")
    precondition(scanner.inspect(plist, section: .login) == nil)
    let executableLink = apps + "/Helper"
    try fm.createSymbolicLink(atPath: executableLink, withDestinationPath: offline + "/tool")
    try service(plist, program: executableLink)
    precondition(scanner.inspect(plist, section: .login) == nil)
    try fm.removeItem(atPath: executableLink)
    try fm.createSymbolicLink(atPath: executableLink, withDestinationPath: apps + "/GoneTool")
    precondition(scanner.inspect(plist, section: .login)?.action == .review)

    let relative = root + "/opt/homebrew/bin/relative"
    try fm.createSymbolicLink(atPath: relative, withDestinationPath: "../Cellar/missing/bin/tool")
    try service(plist, program: relative)
    precondition(scanner.inspect(plist, section: .login)?.action == .review)

    let externalAgent = agents + "/external.plist"
    try fm.createSymbolicLink(atPath: externalAgent, withDestinationPath: external + "/agent.plist")
    precondition(scanner.inspect(externalAgent, section: .login) == nil)

    let url = URL(fileURLWithPath: apps + "/Gone App.app", isDirectory: true)
    let ls = "path: \(url.path) (0xDEAD)\npath: \(url.path) (0x1)\npath: \(apps)/Old.app (0x20)"
    let btm = "    URL: \(url.absoluteString)\n URL: Contents/Library/LoginItems/Helper.app"
    var basic = Report()
    scanner.addRecords(ls, background: false, report: &basic)
    precondition(!basic.loginRecordsChecked)
    mustFail { _ = try scanner.addingLoginRecords(to: basic, read: { throw Issue("취소") }) }
    mustFail { _ = try scanner.addingLoginRecords(to: basic, read: { "" }) }
    precondition(!basic.loginRecordsChecked && basic.items.count == 1)
    let expanded = try scanner.addingLoginRecords(to: basic, read: { btm })
    precondition(expanded.loginRecordsChecked && expanded.items.count == 2)
    precondition(expanded.uniqueItems.first?.action == .unregister)
    let repeated = try scanner.addingLoginRecords(to: expanded, read: { fatalError("Duplicate request") })
    precondition(repeated.items == expanded.items)

    var report = basic
    scanner.addRecords(btm, background: true, report: &report)
    precondition(report.items.count == 2 && report.items[0].action == .unregister)
    precondition(report.items[1].action == .review && report.items[1].path == url.path)
    precondition(report.warnings.isEmpty)
    scanner.addRecords("invalid", background: true, report: &report)
    precondition(report.warnings.count == 1)
    let extensions = """
    * * ABCDE12345 local.example.present (1.0/1) Present [activated enabled]
    * * ABCDE12345 local.example.orphan (2/2) Old Network Tool [activated enabled]
    """
    report.bundledExtensions.insert("local.example.present")
    scanner.addExtensions(extensions, report: &report)
    precondition(report.items.count == 3)
    precondition(report.items.last?.name == "Old Network Tool")
    precondition(report.items.last?.action == .review)
    let trashApp = home + "/.Trash/Archived.app"
    try folder(trashApp)
    var trashReport = Report()
    scanner.addRecords("path: " + trashApp + " (0x10)", background: false, report: &trashReport)
    precondition(trashReport.items.first?.action == .review)
    scanner.addRecords("path: " + apps + "/../Other.app (0x11)", background: false, report: &trashReport)
    precondition(trashReport.items.count == 1)

    let bundle = home + "/.Trash/Example.app"
    let untouched = home + "/.Trash/Keep.txt"
    try Data().write(to: URL(fileURLWithPath: untouched))
    try folder(bundle + "/Contents")
    let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "example.app"]
    let encoded = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try encoded.write(to: URL(fileURLWithPath: bundle + "/Contents/Info.plist"))
    let lsRecord = "path: \(bundle) (0x10)"
    let loginRecord = "URL: " + URL(fileURLWithPath: bundle).absoluteString
    // This bundle has only a background record, with no LaunchServices entry.
    let loginOnlyPath = home + "/.Trash/Background Only.app"
    try fm.copyItem(atPath: bundle, toPath: loginOnlyPath)
    let loginOnlyURL = URL(fileURLWithPath: loginOnlyPath).absoluteString
    var loginOnly = Report()
    scanner.addRecords("URL: " + loginOnlyURL, background: true, report: &loginOnly)
    let loginItem = loginOnly.uniqueItems[0]
    precondition(loginItem.section == .login && loginItem.action == .deleteApp)
    let contents = loginOnlyPath + "/Contents"
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: contents)
    var requested = false
    let fallback = scanner.clean([loginItem], authorizedRemove: { item in
        precondition(item == loginItem)
        requested = true
        throw Issue("취소")
    }, readRegistry: { "" }, rescan: { Report() })
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: contents)
    precondition(requested && fallback.manualDeletes.map(\.path) == [loginOnlyPath])
    precondition(!fallback.details.contains { $0.contains(Finding.refreshLoginItems) })
    let changed = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "changed.app"]
    let changedData = try PropertyListSerialization.data(fromPropertyList: changed, format: .xml, options: 0)
    let loginInfo = URL(fileURLWithPath: loginOnlyPath + "/Contents/Info.plist")
    try changedData.write(to: loginInfo)
    let stale = scanner.clean([loginItem], readRegistry: { "" }, rescan: { Report() })
    precondition(stale.manualDeletes.isEmpty && FileState.read(loginOnlyPath) == .folder)
    try encoded.write(to: loginInfo)
    let standard = scanner.clean([loginItem], readRegistry: { "" }, rescan: { Report() })
    precondition(standard.details.contains { $0.contains(Finding.refreshLoginItems) })
    precondition(!standard.details.contains { $0.contains("로그인 기록 남음") })
    precondition(FileState.read(loginOnlyPath) == .absent)
    precondition(FileState.read(bundle) == .folder)

    // Fail deterministically after removing metadata. No real permissions or user files.
    func interruptedRemoval(loseParent: Bool) throws {
        let parent = home + "/.Trash/Recovery-" + UUID().uuidString
        let original = parent + "/Interrupted.app"
        try folder(parent)
        try fm.copyItem(atPath: bundle, toPath: original)
        let finding = scanner.trashedBundle(original)!
        let registry = "path: " + original + " (0x39)"
        var attempted = ""
        let outcome = scanner.clean([finding], removeStaged: { staged in
            attempted = staged
            try fm.removeItem(atPath: staged + "/Contents/Info.plist")
            if loseParent { try fm.removeItem(atPath: parent) }
            throw Issue("fixture: stopped")
        }, readRegistry: { registry }, removeRegistration: { _ in
            fatalError("A failed deletion cannot unregister an app")
        }, rescan: {
            var after = Report()
            scanner.addRecords("URL: " + URL(fileURLWithPath: original).absoluteString,
                               background: true, report: &after)
            return after
        })
        precondition(!attempted.isEmpty)
        let survivor = loseParent ? attempted : original
        precondition(outcome.manualDeletes.map(\.path) == [survivor])
        precondition(outcome.details.contains { $0.contains("fixture: stopped") })
        precondition(!outcome.details.contains { $0.contains("정리 완료") || $0.contains("영구 삭제") })
        precondition(FileState.read(survivor + "/Contents/Info.plist") == .absent)
        precondition(scanner.trashedDirectoryIdentity(survivor) == finding.identity)
        precondition(scanner.trashedBundle(survivor) == nil)
        mustFail { try scanner.deleteFromTrash(finding) }
        let reveal = outcome.manualDeletes[0]
        precondition(reveal.canReveal(using: scanner))
        let replacement = survivor + ".original"
        try fm.moveItem(atPath: survivor, toPath: replacement)
        try fm.copyItem(atPath: replacement, toPath: survivor)
        precondition(!reveal.canReveal(using: scanner))
        try fm.removeItem(atPath: survivor)
        try fm.createSymbolicLink(atPath: survivor, withDestinationPath: replacement)
        precondition(!reveal.canReveal(using: scanner))
        if loseParent {
            precondition(FileState.read(original) == .absent)
            precondition(outcome.details.contains { $0.contains("복원 실패") && $0.contains(attempted) })
        } else {
            precondition(FileState.read(attempted) == .absent)
        }
    }
    try interruptedRemoval(loseParent: false)
    try interruptedRemoval(loseParent: true)

    var candidates = Report()
    scanner.addRecords(lsRecord, background: false, report: &candidates)
    scanner.addRecords(loginRecord, background: true, report: &candidates)
    precondition(candidates.items.count == 2 && candidates.uniqueItems.count == 1)
    let candidate = candidates.uniqueItems[0]
    precondition(candidate.action == .deleteApp)
    let replaced = home + "/.Trash/Original.app"
    try fm.moveItem(atPath: bundle, toPath: replaced)
    try fm.copyItem(atPath: replaced, toPath: bundle)
    mustFail { try scanner.deleteFromTrash(candidate) }
    try fm.removeItem(atPath: bundle)
    try fm.moveItem(atPath: replaced, toPath: bundle)
    let shortcut = home + "/.Trash/Link"
    try fm.createSymbolicLink(atPath: shortcut, withDestinationPath: apps)
    precondition(scanner.trashedBundle(shortcut + "/Missing.app") == nil)
    precondition(scanner.trashedBundle(home + "/.Trash/../Applications/Example.app") == nil)

    // No prompt or system registry mutation during tests.
    var requests = 0
    let cancel: (Finding) throws -> Void = { selected in
        precondition(selected == candidate)
        requests += 1
        throw Issue("취소")
    }
    mustFail { try scanner.deleteFromTrash(candidate, needsAuthorization: { _ in true }) }
    mustFail { try scanner.deleteFromTrash(candidate, needsAuthorization: { _ in true },
                                            authorizedRemove: cancel) }
    precondition(requests == 1 && FileState.read(bundle) == .folder)
    mustFail { try scanner.deleteFromTrash(candidate, needsAuthorization: { _ in false },
                                            authorizedRemove: cancel, stage: { _, _ in
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
    }) }
    precondition(requests == 2 && FileState.read(bundle) == .folder)
    mustFail { try scanner.deleteFromTrash(candidate, needsAuthorization: { _ in false },
                                            authorizedRemove: cancel, stage: { _, _ in
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))
    }) }
    precondition(requests == 2)
    mustFail { try scanner.deleteFromTrash(candidate, needsAuthorization: { _ in true },
                                            authorizedRemove: { _ in }) }
    mustFail { _ = try ProtectedRemoval.arguments(for: candidate) }
    let protectedPath = home + "/.Trash/Protected app's copy.app"
    try fm.copyItem(atPath: bundle, toPath: protectedPath)
    let protected = scanner.trashedBundle(protectedPath)!
    try scanner.deleteFromTrash(protected, needsAuthorization: { _ in true }, authorizedRemove: { item in
        precondition(item.path == protectedPath)
        try fm.removeItem(atPath: item.path)
        throw Issue("fixture: completed before the authorization error was received")
    })
    precondition(FileState.read(protectedPath) == .absent)
    precondition(FileState.read(bundle) == .folder)
    let delayedPath = home + "/.Trash/Delayed.app"
    try fm.copyItem(atPath: bundle, toPath: delayedPath)
    let delayed = scanner.trashedBundle(delayedPath)!
    mustFail { try ProtectedRemoval.waitForRemoval(delayed, attempts: 1, pause: {}) }
    var ticks = 0
    try ProtectedRemoval.waitForRemoval(delayed, attempts: 4, pause: {
        ticks += 1
        if ticks == 2 { try! fm.removeItem(atPath: delayedPath) }
    })
    precondition(ticks == 2)
    let absent = report.items[0]
    let deadLink = scanner.inspect(old, section: .login)!
    var removed: [String] = []
    let remaining = "path: \(absent.path) (0x20)"
    let selected = candidates.items + [absent, deadLink, report.items[1]]
    let helper = bundle + "/Contents/Library/LoginItems/Example Helper.app"
    let registry = [
        lsRecord, remaining, "path: \(helper) (0x33)", "path: \(helper) (0x34)",
        "path: \(bundle)/Contents/Library/LoginItems/../Other.app (0x92)",
        "path: \(bundle)/Contents/Library/Other.app (0x21)"
    ].joined(separator: "\n")
    let result = scanner.clean(selected, readRegistry: { registry },
                               removeRegistration: { removed.append($0) }, rescan: {
        var updated = Report()
        scanner.addRecords(remaining, background: false, report: &updated)
        scanner.addRecords(loginRecord, background: true, report: &updated)
        return updated
    })
    precondition(removed == [helper, bundle, absent.path])
    precondition(FileState.read(bundle) == .absent)
    precondition(FileState.read(untouched) == .regular)
    precondition(result.moves.count == 1)
    precondition(result.details.contains("앱 목록 기록 남음 · " + absent.path))
    precondition(result.details.contains("파일 정리 완료 · 로그인 기록 남음 · " + bundle))
    let guidance = result.details.first ?? ""
    precondition(guidance.contains("⌘Q로 완전히 종료한 뒤 다시 열어"))
    precondition(guidance.contains("추가 정리는 필요 없습니다"))
    precondition(result.rescanned.items.contains {
        $0.section == .login && $0.path == bundle && $0.reason.contains(guidance)
    })
    try result.moves[0].restore()
    precondition(FileState.read(old) == .link)
    try folder(absent.path)
    let refused = scanner.clean([absent], readRegistry: { remaining },
                                removeRegistration: { _ in fatalError("Existing app") }, rescan: { Report() })
    precondition(refused.details.first?.contains("오류") == true)
}

do {
    defer { try? fm.removeItem(atPath: root) }
    try exercise()
    print("PASS • temporary app, agent, restore, collision, changed target, registry parsing, protected deletion, cancellation, staging denial, asynchronous removal, scoped login helpers, interrupted removal and failed restoration")
}
