import Foundation
import Darwin

enum Section: String, CaseIterable {
    case apps = "앱 목록"
    case login = "로그인 항목"
    case systemExtension = "시스템 확장"
}

enum Action: String {
    case trash = "휴지통으로 이동"
    case unregister = "목록 기록 제거"
    case deleteApp = "휴지통 앱 영구 삭제"
    case review = "직접 확인"
}

struct Finding: Hashable, Identifiable {
    let section: Section
    let action: Action
    let path: String
    let reason: String
    let target: String
    var identity: Move.Identity? = nil
    static let refreshLoginItems = "시스템 설정 앱을 ⌘Q로 완전히 종료한 뒤 다시 열어 보세요. 목록에서 항목이 사라졌다면 추가 정리는 필요 없습니다."

    var id: String { section.rawValue + path }
    var name: String {
        if section == .systemExtension { return target }
        let file = (path as NSString).lastPathComponent
        return (file as NSString).deletingPathExtension
    }
}

struct Report {
    var items: [Finding] = []
    var warnings: [String] = []
    var checked = 0
    var bundledExtensions = Set<String>()
    var loginRecordsChecked = false

    mutating func sortItems() {
        items.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.section == .apps && $1.section != .apps
        }
    }

    // The same app can be referenced by both LaunchServices and Background Task Management.
    var uniqueItems: [Finding] {
        var paths = Set<String>()
        return items.filter { paths.insert($0.path).inserted }
    }
}

enum FileState {
    case absent, link, regular, folder, other

    static func read(_ path: String, follow: Bool = false) -> FileState {
        var info = stat()
        let result = follow ? stat(path, &info) : lstat(path, &info)
        if result != 0 {
            return errno == ENOENT || errno == ENOTDIR ? .absent : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .link
        case S_IFREG: return .regular
        case S_IFDIR: return .folder
        default: return .other
        }
    }
}

struct Scanner {
    let home: String
    let global: String
    let files = FileManager.default

    init(home: String = NSHomeDirectory(), global: String = "") {
        self.home = home
        self.global = global
    }

    var appRoots: [String] { [global + "/Applications", home + "/Applications"] }
    var startupRoots: [String] {
        [home + "/Library/LaunchAgents", global + "/Library/LaunchAgents",
         global + "/Library/LaunchDaemons"]
    }

    // Only local application paths qualify. Ignore detached volumes and unreadable paths.
    func local(_ path: String) -> Bool {
        let parts = path.components(separatedBy: "/").dropFirst()
        guard !parts.contains(".."), !parts.contains("."), !parts.contains("") else { return false }
        let roots = appRoots + [global + "/Library", home + "/Library",
                                global + "/opt/homebrew", global + "/usr/local", home + "/.local"]
        return roots.contains { path.hasPrefix($0 + "/") }
    }

    // ENOENT below an unresolved directory link can mean a disconnected volume.
    private func missingLocalFile(_ path: String) -> Bool {
        guard local(path), FileState.read(path) == .absent else { return false }
        var parent = (path as NSString).deletingLastPathComponent
        while parent != "/" {
            switch FileState.read(parent) {
            case .absent:
                parent = (parent as NSString).deletingLastPathComponent
            case .folder:
                return true
            case .link, .regular, .other:
                return false
            }
        }
        return false
    }

    private func missingLinkTarget(_ path: String, forReview: Bool = false) -> String? {
        guard let raw = try? files.destinationOfSymbolicLink(atPath: path) else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        let joined = raw.hasPrefix("/") ? raw : parent + "/" + raw
        // Normalize relative paths such as Homebrew's ../Cellar only for review, never for trashing.
        let target = forReview ? URL(fileURLWithPath: joined).standardized.path : joined
        guard missingLocalFile(target), FileState.read(path, follow: true) == .absent else { return nil }
        return target
    }

    func brokenLink(_ path: String, section: Section) -> Finding? {
        guard let target = missingLinkTarget(path) else { return nil }
        return Finding(section: section, action: .trash, path: path,
                       reason: "연결 대상이 사라져 링크만 휴지통으로 옮길 수 있습니다.", target: target, identity: try? Move.Identity(path))
    }

    func executable(_ path: String, section: Section) -> String? {
        let info = section == .apps ? path + "/Contents/Info.plist" : path
        guard let data = files.contents(atPath: info),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        if section == .apps {
            guard let name = dict["CFBundleExecutable"] as? String,
                  !name.isEmpty, !name.contains("/") else { return nil }
            return path + "/Contents/MacOS/" + name
        }
        guard dict["Label"] is String else { return nil }
        let arguments = dict["ProgramArguments"] as? [String]
        return dict["Program"] as? String ?? arguments?.first
    }

    func inspect(_ path: String, section: Section) -> Finding? {
        let state = FileState.read(path)
        if state == .link { return brokenLink(path, section: section) }
        guard state == (section == .apps ? .folder : .regular),
              let program = executable(path, section: section) else { return nil }
        let link = FileState.read(program) == .link
        if link {
            guard local(program), missingLinkTarget(program, forReview: true) != nil else { return nil }
        } else {
            guard missingLocalFile(program) else { return nil }
        }
        let action: Action = section == .login && !link ? .trash : .review
        return Finding(section: section, action: action, path: path,
                       reason: "실행 파일을 찾을 수 없습니다.", target: program, identity: try? Move.Identity(path))
    }

    func collectExtensions(_ app: String, report: inout Report) {
        let folder = app + "/Contents/Library/SystemExtensions"
        guard let names = try? files.contentsOfDirectory(atPath: folder) else { return }
        for name in names where name.hasSuffix(".systemextension") {
            let info = folder + "/" + name + "/Contents/Info.plist"
            guard let data = files.contents(atPath: info),
                  let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = metadata["CFBundleIdentifier"] as? String else { continue }
            report.bundledExtensions.insert(id)
        }
    }

    func addExtensions(_ output: String, report: inout Report) {
        var parsed = 0
        var seen = Set<String>()
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let state = fields.firstIndex(where: { $0.hasPrefix("[") }),
                  let version = fields.firstIndex(where: { $0.hasPrefix("(") }),
                  version >= 2, state > version + 1 else { continue }
            let identifier = fields[version - 1]
            guard identifier.contains("."), seen.insert(identifier).inserted else { continue }
            parsed += 1
            report.checked += 1
            if report.bundledExtensions.contains(identifier) || identifier.hasPrefix("com.apple.") { continue }
            let title = fields[(version + 1)..<state].joined(separator: " ")
            let status = fields[state...].joined(separator: " ")
            report.items.append(Finding(section: .systemExtension, action: .review,
                                        path: identifier, reason: "검사한 앱에서 이 확장의 원본을 찾지 못했습니다. " + status,
                                        target: title))
        }
        if parsed == 0 && !output.contains("0 extension(s)") {
            report.warnings.append("시스템 확장 기록 형식 확인 필요")
        }
    }

    func scanDirectory(_ root: String, section: Section, depth: Int, report: inout Report) {
        if FileState.read(root) == .absent { return }
        guard FileState.read(root) == .folder,
              let names = try? files.contentsOfDirectory(atPath: root) else {
            report.warnings.append("폴더 확인 필요  \(root)")
            return
        }
        let suffix = section == .apps ? ".app" : ".plist"
        for name in names where !name.hasPrefix(".") {
            let path = root + "/" + name
            if name.hasSuffix(suffix) {
                report.checked += 1
                if section == .apps && FileState.read(path) == .folder {
                    collectExtensions(path, report: &report)
                }
                if let item = inspect(path, section: section) { report.items.append(item) }
            } else if depth > 0 && FileState.read(path) == .folder {
                scanDirectory(path, section: section, depth: depth - 1, report: &report)
            }
        }
    }

    func appPath(_ path: String) -> Bool {
        guard path.hasSuffix(".app"), !path.contains(".app/") else { return false }
        return appRoots.contains { path.hasPrefix($0 + "/") }
    }

    // A registry string alone must never authorize deleting a directory.
    func trashedDirectoryIdentity(_ path: String) -> Move.Identity? {
        let trash = home + "/.Trash"
        guard path.hasPrefix(trash + "/"), path.hasSuffix(".app"), !path.contains(".app/"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              FileState.read(trash) == .folder, FileState.read(path) == .folder else { return nil }
        var parent = trash
        let components = path.dropFirst(trash.count + 1).components(separatedBy: "/")
        for component in components {
            guard !component.isEmpty, !component.hasPrefix(".") else { return nil }
            parent += "/" + component
            guard FileState.read(parent) == .folder else { return nil }
        }
        return try? Move.Identity(path)
    }

    func trashedBundle(_ path: String) -> Finding? {
        guard let identity = trashedDirectoryIdentity(path) else { return nil }
        let info = path + "/Contents/Info.plist"
        guard FileState.read(path + "/Contents") == .folder, FileState.read(info) == .regular,
              let data = files.contents(atPath: info),
              let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              metadata["CFBundlePackageType"] as? String == "APPL",
              let identifier = metadata["CFBundleIdentifier"] as? String, !identifier.isEmpty else { return nil }
        return Finding(section: .apps, action: .deleteApp, path: path,
                       reason: "휴지통에 앱 본체가 남아 있습니다.", target: identifier, identity: identity)
    }

    func appRecordPath(_ row: String) -> String? {
        guard row.hasPrefix("path:") else { return nil }
        var path = row.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if let suffix = path.range(of: #" \(0x[0-9a-fA-F]+\)$"#, options: .regularExpression) {
            path.removeSubrange(suffix)
        }
        return path
    }

    func loginHelpers(in output: String, bundle: String) -> [String] {
        let prefix = bundle + "/Contents/Library/LoginItems/"
        var matches = Set<String>()
        for line in output.split(separator: "\n") {
            guard let path = appRecordPath(line.trimmingCharacters(in: .whitespaces)),
                  path.hasPrefix(prefix), path.hasSuffix(".app") else { continue }
            let name = path.dropFirst(prefix.count)
            guard !name.contains("/"), !name.hasPrefix(".") else { continue }
            matches.insert(path)
        }
        return matches.sorted()
    }

    func addRecords(_ output: String, background: Bool, report: inout Report) {
        let prefix = background ? "URL:" : "path:"
        var seen = Set(report.items.filter { $0.section == (background ? .login : .apps) }.map(\.path))
        var parsed = 0
        for line in output.split(separator: "\n") {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard row.hasPrefix(prefix) else { continue }
            var path = row.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if background {
                guard path.hasPrefix("file:///"), let url = URL(string: path) else { continue }
                path = url.path
            } else {
                guard let registered = appRecordPath(row) else { continue }
                path = registered
            }
            guard path.hasPrefix("/") else { continue }
            parsed += 1
            if path.hasSuffix("/") { path.removeLast() }
            let inTrash = path.hasPrefix(home + "/.Trash/") && path.hasSuffix(".app") && !path.contains(".app/")
            let isPlist = startupRoots.contains { (path as NSString).deletingLastPathComponent == $0 } && path.hasSuffix(".plist")
            guard appPath(path) || inTrash || (background && isPlist) else { continue }
            guard !path.split(separator: "/").contains(".."), !path.contains("//"),
                  !path.split(separator: "/").contains(".") else { continue }
            let state = FileState.read(path)
            guard state == .absent || (inTrash && state == .folder) else { continue }
            guard seen.insert(path).inserted else { continue }
            if inTrash && state == .folder {
                if let app = trashedBundle(path) {
                    let item = Finding(section: background ? .login : .apps, action: app.action,
                                       path: app.path, reason: app.reason, target: app.target, identity: app.identity)
                    report.items.append(item)
                } else {
                    report.items.append(Finding(section: background ? .login : .apps, action: .review,
                                                path: path, reason: "휴지통 앱의 신원을 확인할 수 없습니다.", target: ""))
                    continue
                }
                continue
            }
            let reason = background
                ? "파일은 사라졌지만 macOS에 백그라운드 기록이 남아 있습니다. " + Finding.refreshLoginItems
                : "앱 파일은 이미 사라졌습니다. 목록의 경로 기록만 정리합니다."
            report.items.append(Finding(section: background ? .login : .apps,
                                        action: background ? .review : .unregister,
                                        path: path, reason: reason, target: ""))
        }
        if parsed == 0 {
            report.warnings.append(background ? "백그라운드 기록 형식 확인 필요" : "앱 등록 목록 형식 확인 필요")
        }
    }

    func scan() -> Report {
        var report = Report()
        for root in appRoots { scanDirectory(root, section: .apps, depth: 3, report: &report) }
        for root in startupRoots { scanDirectory(root, section: .login, depth: 0, report: &report) }
        do {
            let apps = try SystemTools.appList()
            addRecords(apps, background: false, report: &report)
        } catch {
            report.warnings.append(error.localizedDescription)
        }
        do {
            let extensions = try SystemTools.run("/usr/bin/systemextensionsctl", ["list"])
            addExtensions(extensions, report: &report)
        } catch {
            report.warnings.append(error.localizedDescription)
        }
        report.sortItems()
        return report
    }

    // sfltool can open a modal authorization prompt. Only run it on explicit request.
    func addingLoginRecords(to base: Report, read: () throws -> String = SystemTools.background) throws -> Report {
        guard !base.loginRecordsChecked else { return base }
        let output = try read()
        var report = base
        let previousWarnings = report.warnings.count
        addRecords(output, background: true, report: &report)
        guard report.warnings.count == previousWarnings else {
            throw Issue("로그인 기록을 읽을 수 없습니다. 권한과 검사 도구를 확인해 주세요.")
        }
        report.loginRecordsChecked = true
        report.sortItems()
        return report
    }
}
