import Foundation
import Darwin

struct Issue: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

enum SystemTools {
    static let register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    // Drain stdout before waiting. LaunchServices output can exceed the pipe buffer.
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw Issue("\((executable as NSString).lastPathComponent) 실행 실패 (\(task.terminationStatus))")
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func background() throws -> String {
        try run("/usr/bin/sfltool", ["dumpbtm"])
    }

    static func appList() throws -> String {
        try run(register, ["-dump"])
    }
}

struct Move {
    let source: String
    let destination: String
    let identity: Identity

    struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanos: Int

        init(_ path: String) throws {
            var data = stat()
            guard lstat(path, &data) == 0 else { throw Issue("파일 상태를 확인할 수 없습니다.") }
            device = data.st_dev
            inode = data.st_ino
            birthSeconds = data.st_birthtimespec.tv_sec
            birthNanos = data.st_birthtimespec.tv_nsec
        }
    }

    // Preserve the link itself, including for dangling symlinks. Never overwrite on restore.
    static func relocate(_ source: String, to destination: String) throws {
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EACCES || code == EPERM {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "이동 권한이 필요합니다. Finder에서 해당 파일을 확인해 주세요."])
            }
            if code == EEXIST { throw Issue("같은 이름의 항목이 있어 이동을 중단했습니다.") }
            throw Issue(String(cString: strerror(code)))
        }
    }

    func restore() throws {
        guard try Identity(destination) == identity else { throw Issue("휴지통에서 파일이 변경되었습니다.") }
        try Self.relocate(destination, to: source)
        rmdir((destination as NSString).deletingLastPathComponent)
    }
}

// A verified deletion may fail after Info.plist has already been removed.
struct RemovalFailure: LocalizedError {
    let path: String
    let removal: Error
    var restore: Error? = nil

    var errorDescription: String? {
        guard let restore = restore else { return removal.localizedDescription }
        return """
        삭제 실패 · \(removal.localizedDescription)
        원래 위치로 복원 실패 · \(restore.localizedDescription)
        임시 경로 · \(path)
        """
    }
}

extension Scanner {
    func moveToTrash(_ item: Finding) throws -> Move {
        let parent = (item.path as NSString).deletingLastPathComponent
        let name = (item.path as NSString).lastPathComponent
        let login = startupRoots.contains(parent) && name.hasSuffix(".plist")
        let app = appPath(item.path) && FileState.read(item.path) == .link
        guard item.action == .trash, login || app, local(item.path),
              !name.hasPrefix("."), FileState.read(parent) == .folder else {
            throw Issue("정리 범위를 벗어난 경로입니다.")
        }
        let identity = try Move.Identity(item.path)
        guard item.identity == identity, inspect(item.path, section: item.section) == item else {
            throw Issue("검사 후 상태가 바뀌었습니다. 다시 검사해 주세요.")
        }
        let trash = home + "/.Trash"
        guard FileState.read(trash) == .folder else { throw Issue("휴지통에 접근할 수 없습니다.") }
        let folder = trash + "/GhostSweep-" + UUID().uuidString
        try files.createDirectory(atPath: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let destination = folder + "/" + name
        do {
            try Move.relocate(item.path, to: destination)
        } catch {
            rmdir(folder)
            throw error
        }
        return Move(source: item.path, destination: destination, identity: identity)
    }

    // Report sections describe discovery, not the identity of the selected bundle.
    func matchesTrashedBundle(_ item: Finding, at newPath: String? = nil) -> Bool {
        guard item.action == .deleteApp, let identity = item.identity,
              let current = trashedBundle(newPath ?? item.path) else { return false }
        return current.identity == identity && current.target == item.target
    }

    private func removeProtectedApp(_ item: Finding, using operation: ((Finding) throws -> Void)?) throws {
        guard matchesTrashedBundle(item) else {
            throw Issue("선택한 앱이 변경되었습니다. 다시 검사해 주세요.")
        }
        guard let operation = operation else {
            throw Issue("보호된 앱입니다. 관리자 인증을 선택하거나 Finder에서 남은 항목을 확인하세요.")
        }
        do {
            try operation(item)
            guard FileState.read(item.path) == .absent else {
                throw Issue("휴지통에 앱이 남아 있습니다. 다시 확인해 주세요.")
            }
        } catch {
            // This operation runs in place. Staged failures must never use this shortcut.
            if FileState.read(item.path) == .absent { return }
            throw RemovalFailure(path: item.path, removal: error)
        }
    }

    func deleteFromTrash(_ item: Finding,
                         needsAuthorization: (String) -> Bool = ProtectedRemoval.required,
                         authorizedRemove: ((Finding) throws -> Void)? = nil,
                         removeStaged: (String) throws -> Void = FileManager.default.removeItem(atPath:),
                         stage: (String, String) throws -> Void = Move.relocate) throws {
        guard matchesTrashedBundle(item) else {
            throw Issue("앱 위치나 내용이 바뀌었습니다. 다시 검사해 주세요.")
        }
        if needsAuthorization(item.path) {
            try removeProtectedApp(item, using: authorizedRemove)
            return
        }
        // Isolate the selected bundle and verify the moved object before recursive removal.
        let folder = home + "/.Trash/GhostSweep-" + UUID().uuidString
        try files.createDirectory(atPath: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { rmdir(folder) }
        let name = (item.path as NSString).lastPathComponent
        let staged = folder + "/" + name
        do {
            try stage(item.path, staged)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
                   (error.code == Int(EPERM) || error.code == Int(EACCES)) {
            try removeProtectedApp(item, using: authorizedRemove)
            return
        }
        do {
            guard matchesTrashedBundle(item, at: staged) else {
                throw Issue("선택한 앱이 교체되었습니다.")
            }
            try removeStaged(staged)
        } catch let removal {
            do {
                try Move.relocate(staged, to: item.path)
            } catch {
                throw RemovalFailure(path: staged, removal: removal, restore: error)
            }
            throw RemovalFailure(path: item.path, removal: removal)
        }
    }
}
