import Foundation

// A partial bundle can be located in Finder, but cannot authorize another deletion.
struct FinderCandidate {
    let item: Finding
    let path: String
    let allowsMissingInfo: Bool

    init(_ item: Finding, after error: Error) {
        let failure = error as? RemovalFailure
        self.item = item
        path = failure?.path ?? item.path
        allowsMissingInfo = failure != nil
    }

    func canReveal(using scanner: Scanner) -> Bool {
        guard item.action == .deleteApp, let identity = item.identity else { return false }
        if scanner.matchesTrashedBundle(item, at: path) { return true }
        guard allowsMissingInfo, scanner.trashedDirectoryIdentity(path) == identity else { return false }
        let contents = path + "/Contents"
        switch FileState.read(contents) {
        case .absent:
            return true
        case .folder:
            return FileState.read(contents + "/Info.plist") == .absent
        default:
            return false
        }
    }
}

struct CleanupResult {
    var moves: [Move] = []
    var details: [String] = []
    var manualDeletes: [FinderCandidate] = []
    var rescanned = Report()
}

extension Scanner {
    func clean(_ selection: [Finding],
               authorizedRemove: ((Finding) throws -> Void)? = nil,
               removeStaged: (String) throws -> Void = FileManager.default.removeItem(atPath:),
               readRegistry: () throws -> String = SystemTools.appList,
               removeRegistration: (String) throws -> Void = { path in
                   _ = try SystemTools.run(SystemTools.register, ["-u", path])
               },
               rescan: (() -> Report)? = nil) -> CleanupResult {
        var result = CleanupResult()
        var seen = Set<String>()
        var completed = Set<String>()
        var attempts: [Finding] = []
        let needsRegistry = selection.contains { $0.action == .unregister || $0.action == .deleteApp }
        var current = Report()
        var registry = ""
        if needsRegistry {
            do {
                registry = try readRegistry()
                addRecords(registry, background: false, report: &current)
            } catch {
                current.warnings.append(error.localizedDescription)
            }
        }
        func unregister(_ item: Finding) throws {
            guard FileState.read(item.path) == .absent else {
                throw Issue("앱이 다시 나타났습니다. 다시 검사해 주세요.")
            }
            completed.insert(item.path)
            attempts.append(item)
            let children = loginHelpers(in: registry, bundle: item.path)
            for child in children where FileState.read(child) == .absent {
                do {
                    try removeRegistration(child)
                } catch {
                    result.details.append("로그인 도우미 기록 확인 필요 · " + child)
                }
            }
            try removeRegistration(item.path)
        }
        for item in selection where seen.insert(item.path).inserted {
            do {
                switch item.action {
                case .trash:
                    let move = try moveToTrash(item)
                    completed.insert(item.path)
                    result.moves.append(move)
                    result.details.append("휴지통으로 이동 · " + item.path)
                case .deleteApp:
                    let registered = current.items.contains { $0.path == item.path && $0.action == .deleteApp }
                    try deleteFromTrash(item, authorizedRemove: authorizedRemove, removeStaged: removeStaged)
                    completed.insert(item.path)
                    result.details.append("앱 영구 삭제 · " + item.path)
                    if registered {
                        try unregister(item)
                    } else if !current.warnings.isEmpty {
                        result.details.append("앱 목록 확인 필요 · " + item.path)
                    }
                case .unregister:
                    guard current.items.contains(item), FileState.read(item.path) == .absent else {
                        throw Issue("등록 경로나 파일 상태가 바뀌었거나 확인할 수 없습니다.")
                    }
                    try unregister(item)
                case .review:
                    result.details.append("직접 확인 · " + item.path)
                }
            } catch {
                let candidate = FinderCandidate(item, after: error)
                if candidate.canReveal(using: self) {
                    result.manualDeletes.append(candidate)
                }
                result.details.append("처리 중 오류 · \(item.path)\n\(error.localizedDescription)")
            }
        }

        let updated = rescan?() ?? scan()
        result.rescanned = updated
        for item in attempts {
            let remains = updated.items.contains { $0.path == item.path && $0.section == .apps }
            if !updated.warnings.isEmpty {
                result.details.append("앱 목록 재확인 필요 · " + item.path)
            } else if remains {
                result.details.append("앱 목록 기록 남음 · " + item.path)
            } else {
                result.details.append("앱 목록 기록 사라짐 · " + item.path)
            }
        }
        var needsSettingsRefresh = false
        for path in completed {
            let loginRecord = updated.items.contains { $0.path == path && $0.section == .login }
            guard loginRecord else { continue }
            if FileState.read(path) == .absent {
                result.details.append("파일 정리 완료 · 로그인 기록 남음 · " + path)
                needsSettingsRefresh = true
            } else {
                result.details.append("로그인 기록 남음 · " + path)
            }
        }
        if needsSettingsRefresh {
            result.details.insert(Finding.refreshLoginItems, at: 0)
        } else if !updated.loginRecordsChecked && !completed.isEmpty {
            result.details.append("로그인 기록은 추가 검사에서 확인할 수 있습니다. 목록에 이름이 계속 보인다면 " + Finding.refreshLoginItems)
        }
        return result
    }
}
