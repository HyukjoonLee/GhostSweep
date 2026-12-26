import Foundation

struct CleanupResult {
    var moves: [Move] = []
    var details: [String] = []
    var manualDeletes: [String] = []
    var rescanned = Report()
}

extension Scanner {
    func clean(_ selection: [Finding],
               authorizedRemove: ((Finding) throws -> Void)? = nil,
               readRegistry: () throws -> String = SystemTools.appList,
               removeRegistration: (String) throws -> Void = { path in
                   _ = try SystemTools.run(SystemTools.register, ["-u", path])
               },
               rescan: (() -> Report)? = nil) -> CleanupResult {
        var result = CleanupResult()
        var seen = Set<String>()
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
                    result.moves.append(move)
                    result.details.append("휴지통으로 이동 · " + item.path)
                case .deleteApp:
                    let registered = current.items.contains { $0.path == item.path && $0.action == .deleteApp }
                    do {
                        try deleteFromTrash(item, authorizedRemove: authorizedRemove)
                    } catch {
                        guard FileState.read(item.path) == .absent else { throw error }
                        result.details.append("다시 확인한 결과 앱 파일이 사라졌습니다 · " + item.path)
                        if registered { try unregister(item) }
                        continue
                    }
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
                if item.action == .deleteApp, trashedBundle(item.path) == item {
                    result.manualDeletes.append(item.path)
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
        for path in seen {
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
        }
        return result
    }
}
