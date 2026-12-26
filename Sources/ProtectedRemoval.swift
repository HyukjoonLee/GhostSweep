import Foundation
import Darwin

enum ProtectedRemoval {
    // Keep the path and identity in separate arguments. Never evaluate file names as code.
    // Pin the directory before walking it physically, on this filesystem only.
    static let command = """
    set -eu
    export PATH=/usr/bin:/bin
    cd -P "$1"
    test "$PWD" = "$1"
    test "$(/usr/bin/stat -f '%d:%i' .)" = "$2"
    test -d Contents
    test ! -L Contents
    test -f Contents/Info.plist
    test ! -L Contents/Info.plist
    test "$(/usr/bin/stat -f '%d:%i' Contents/Info.plist)" = "$3"
    /usr/bin/find -P -x . -depth -mindepth 1 -delete
    test "$(/usr/bin/stat -f '%d:%i' "$1")" = "$2"
    /bin/rmdir "$1"
    """

    static func required(_ app: String) -> Bool {
        let parent = (app as NSString).deletingLastPathComponent
        let directories = [parent, app, app + "/Contents"]
        return directories.contains(where: { path in
            path.withCString { Darwin.access($0, W_OK | X_OK) != 0 }
        })
    }

    static func arguments(for item: Finding) throws -> [String] {
        guard let identity = item.identity, item.action == .deleteApp,
              let current = Scanner().trashedBundle(item.path),
              current.identity == identity, current.target == item.target else {
            throw Issue("선택한 휴지통 앱이 바뀌었습니다. 다시 검사하세요.")
        }
        let info = try Move.Identity(item.path + "/Contents/Info.plist")
        return ["execute-with-privileges", "/bin/sh", "-c", command, "GhostSweep",
                item.path, "\(identity.device):\(identity.inode)", "\(info.device):\(info.inode)"]
    }

    static func remove(_ item: Finding) throws {
        let args = try arguments(for: item)
        do {
            _ = try SystemTools.run("/usr/bin/security", args)
        } catch {
            if FileState.read(item.path) == .absent { return }
            throw Issue("관리자 인증이 취소되었거나 승인 요청에 실패했습니다. " + error.localizedDescription)
        }
        try waitForRemoval(item)
    }

    // The authorization process can exit before the filesystem operation does.
    // Its console text varies. Only disappearance of the selected path confirms removal.
    static func waitForRemoval(_ item: Finding, attempts: Int = 300,
                               pause: () -> Void = { Thread.sleep(forTimeInterval: 0.1) }) throws {
        for _ in 0..<attempts {
            switch FileState.read(item.path) {
            case .absent:
                return
            case .folder:
                guard try Move.Identity(item.path) == item.identity else {
                    throw Issue("선택한 앱이 교체되었습니다. 다시 검사하세요.")
                }
            default:
                throw Issue("앱 경로에 접근할 수 없거나 형식이 바뀌었습니다. 다시 검사하세요.")
            }
            pause()
        }
        guard FileState.read(item.path) == .absent else {
            throw Issue("삭제 요청 후 30초가 지났습니다. 다시 검사한 뒤 앱이 남아 있으면 Finder에서 확인하세요.")
        }
    }
}
