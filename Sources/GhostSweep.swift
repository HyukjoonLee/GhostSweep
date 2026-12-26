import SwiftUI
import AppKit

final class Model: ObservableObject {
    @Published var report = Report()
    enum Work: String {
        case scan = "앱과 자동 실행 파일을 검사하고 있습니다…"
        case login = "로그인 기록을 확인하고 있습니다. 인증창이 뜨면 승인하거나 취소하세요."
        case cleanup = "선택한 항목을 정리하고 다시 검사하고 있습니다…"
    }

    @Published var work: Work?
    @Published var loginError: String?
    var busy: Bool { work != nil }
    @Published var selection = Set<String>()
    @Published var preview = false
    @Published var moves: [Move] = []
    @Published var message = ""
    @Published var error: String?
    @Published var category: Section?
    @Published var search = ""
    @Published var results: [String] = []
    @Published var showingResults = false
    @Published var manualDeletes: [FinderCandidate] = []

    var filtered: [Finding] {
        let items = category == nil ? report.uniqueItems : report.items
        return items.filter { item in
            if let category = category, category != item.section { return false }
            return search.isEmpty || item.path.localizedCaseInsensitiveContains(search)
                || item.name.localizedCaseInsensitiveContains(search)
        }
    }

    var selected: [Finding] {
        report.uniqueItems.filter { selection.contains($0.path) && $0.action != .review }
    }

    func refresh() {
        guard !busy else { return }
        selection.removeAll()
        work = .scan
        loginError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let report = Scanner().scan()
            DispatchQueue.main.async {
                self.report = report
                self.work = nil
            }
        }
    }

    func checkLoginRecords() {
        guard !busy, !report.loginRecordsChecked else { return }
        let base = report
        work = .login
        loginError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let expanded = try Scanner().addingLoginRecords(to: base)
                DispatchQueue.main.async {
                    self.report = expanded
                    self.work = nil
                }
            } catch {
                DispatchQueue.main.async {
                    self.loginError = "로그인 기록 검사를 완료하지 못했습니다. 일반 검사 결과는 계속 볼 수 있습니다."
                    self.work = nil
                }
            }
        }
    }

    func clean(_ items: [Finding], authorize: Bool) {
        guard !busy, !items.isEmpty else { return }
        work = .cleanup
        loginError = nil
        selection.removeAll()
        DispatchQueue.global(qos: .userInitiated).async {
            let operation: ((Finding) throws -> Void)? = authorize ? ProtectedRemoval.remove : nil
            let result = Scanner().clean(items, authorizedRemove: operation)
            DispatchQueue.main.async {
                self.report = result.rescanned
                self.moves.append(contentsOf: result.moves)
                self.results = result.details
                self.manualDeletes = result.manualDeletes
                self.work = nil
                if result.manualDeletes.isEmpty {
                    self.message = "선택한 \(items.count)개 처리 후 다시 검사했습니다."
                } else {
                    self.message = "휴지통에 앱 \(result.manualDeletes.count)개가 남았습니다. 처리 결과를 확인하세요."
                }
                self.showingResults = true
            }
        }
    }

    func undoMove() {
        guard !busy, let move = moves.last else { return }
        do {
            try move.restore()
            moves.removeLast()
            message = "\((move.source as NSString).lastPathComponent)을 원래 위치에 복원했습니다."
            refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct ItemRow: View {
    let item: Finding
    @Binding var selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if item.action != .review {
                Toggle(item.name, isOn: $selected).labelsHidden().toggleStyle(CheckboxToggleStyle())
            } else {
                Image(systemName: "info.circle").foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(verbatim: item.name).font(.headline)
                    Text(item.section.rawValue).font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Text(item.action.rawValue).font(.callout.bold())
                        .foregroundColor(item.action == .deleteApp ? .red : .accentColor)
                }
                Text(item.reason)
                if item.action == .deleteApp {
                    Text("앱 본체를 영구 삭제합니다. 삭제 후에도 목록에 보이면 시스템 설정을 ⌘Q로 완전히 종료한 뒤 다시 열어 보세요.")
                        .font(.callout).foregroundColor(.red)
                }
                Text(verbatim: item.path).font(.system(.caption, design: .monospaced))
                if !item.target.isEmpty && item.section != .systemExtension {
                    Text(verbatim: "→ " + item.target).font(.system(.caption, design: .monospaced))
                }
                HStack(spacing: 14) {
                    Button(item.section == .systemExtension ? "식별자 복사" : "경로 복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.path, forType: .string)
                    }
                    if item.section != .systemExtension && FileState.read(item.path) != .absent {
                        Button("Finder에서 보기") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                        }
                    }
                    if item.section != .apps {
                        Button("시스템 설정 열기") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }.font(.caption).foregroundColor(.secondary).buttonStyle(PlainButtonStyle())
            }
        }.padding(16).background(Color(NSColor.controlBackgroundColor)).cornerRadius(12)
    }
}

struct CleanupSheet: View {
    @ObservedObject var model: Model
    let items: [Finding]
    @State private var acknowledged = false
    @State private var authorize = false
    var permanent: Bool { items.contains { $0.action == .deleteApp } }
    var protectedNames: [String] {
        items.filter { $0.action == .deleteApp && ProtectedRemoval.required($0.path) }.map(\.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("선택한 \(items.count)개 정리").font(.title2.bold())
            Text("다른 탭에서 선택한 항목도 포함됩니다. 같은 경로는 한 번만 처리합니다.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { item in
                        Text(verbatim: item.action.rawValue + "  ·  " + item.name)
                            .bold().foregroundColor(item.action == .deleteApp ? .red : .primary)
                        Text(verbatim: item.path).font(.system(.caption, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if items.contains(where: { $0.action == .trash }) {
                Text("휴지통으로 옮긴 링크와 자동 실행 파일은 앱 종료 전까지 복원할 수 있습니다.")
            }
            if items.contains(where: { $0.action == .unregister }) {
                Text("목록 기록 제거는 선택한 경로를 macOS 앱 목록에서 해제합니다. 파일은 이미 사라졌습니다.")
            }
            if permanent {
                Text("선택한 휴지통 앱 본체만 영구 삭제하고 앱 목록 기록 제거를 시도합니다. 삭제 후에도 이름이 보이면 시스템 설정을 ⌘Q로 완전히 종료한 뒤 다시 열어 보세요.")
                if !protectedNames.isEmpty {
                    Text(verbatim: "관리자 인증 필요 · " + protectedNames.joined(separator: ", "))
                        .foregroundColor(.orange).lineLimit(2)
                }
                Toggle("보호된 앱은 macOS 관리자 인증으로 삭제 시도", isOn: $authorize)
                    .toggleStyle(CheckboxToggleStyle())
                Toggle("선택한 앱이 영구 삭제되며 복원할 수 없음을 확인했습니다.",
                       isOn: $acknowledged).toggleStyle(CheckboxToggleStyle())
            }
            HStack {
                Spacer()
                Button("취소") { model.preview = false }.keyboardShortcut(.cancelAction)
                Button(permanent ? "영구 삭제 포함 정리" : "선택 항목 정리") {
                    model.preview = false
                    model.clean(items, authorize: authorize)
                }.disabled(model.busy || items.isEmpty || (permanent && !acknowledged) || (!protectedNames.isEmpty && !authorize))
            }
        }.padding(22).frame(width: 590, height: 480)
    }
}

struct LoginRecordStatus: View {
    @ObservedObject var model: Model

    var body: some View {
        HStack(spacing: 10) {
            if model.work == .login {
                Image(systemName: "lock")
                Text("인증을 취소해도 일반 검사 결과와 선택한 항목은 유지됩니다.")
            } else if model.report.loginRecordsChecked && !model.busy {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("macOS 백그라운드 기록까지 검사했습니다.")
            } else {
                Image(systemName: "lock")
                Text("일반 검사에는 자동 실행 파일이 포함됩니다. 백그라운드 기록을 더 보려면 관리자 인증이 필요할 수 있습니다.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("로그인 기록 추가 검사") { model.checkLoginRecords() }
                    .fixedSize()
                    .disabled(model.busy)
            }
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08))
        .cornerRadius(10)
        if let error = model.loginError {
            Text(error).foregroundColor(.orange)
        }
    }
}

struct Dashboard: View {
    @StateObject private var model = Model()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 54, height: 54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("GhostSweep").font(.title.bold())
                        if let credit = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String {
                            Button {
                                NSApp.orderFrontStandardAboutPanel(nil)
                            } label: {
                                Text(verbatim: credit)
                                    .font(.callout)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(PlainButtonStyle())
                            .help("GhostSweep 버전 및 제작자 보기")
                        }
                    }
                    Text(model.work?.rawValue ??
                            "앱·실행 파일·확장 \(model.report.checked)개 검사  ·  정리 후보 \(model.report.uniqueItems.filter { $0.action != .review }.count)개  ·  직접 확인 \(model.report.uniqueItems.filter { $0.action == .review }.count)개")
                        .foregroundColor(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("일반 검사") { model.refresh() }.keyboardShortcut("r").disabled(model.busy)
            }
            HStack {
                Picker("목록", selection: $model.category) {
                    Text("전체").tag(Section?.none)
                    ForEach(Section.allCases, id: \.self) { section in
                        Text(section.rawValue).tag(Optional(section))
                    }
                }.labelsHidden().pickerStyle(SegmentedPickerStyle()).frame(width: 425)
                Spacer()
                TextField("이름 또는 경로 검색", text: $model.search)
                    .textFieldStyle(RoundedBorderTextFieldStyle()).frame(width: 230)
            }
            LoginRecordStatus(model: model)
            if !model.report.warnings.isEmpty {
                Text(model.report.warnings.joined(separator: "\n")).foregroundColor(.orange)
            }
            if model.filtered.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: model.busy ? "magnifyingglass" : "tray").font(.largeTitle)
                    Text(model.busy ? "검사 중에도 탭을 바꾸거나 검색할 수 있습니다." : "현재 목록에서 찾은 항목이 없습니다.")
                }.foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.filtered) { item in
                            ItemRow(item: item, selected: Binding(get: { model.selection.contains(item.path) },
                                set: { checked in
                                    guard model.work != .cleanup else { return }
                                    if checked { model.selection.insert(item.path) }
                                    else { model.selection.remove(item.path) }
                                })).disabled(model.work == .cleanup)
                        }
                    }.padding(.trailing, 6)
                }
            }
            Divider()
            HStack {
                Text(model.message.isEmpty ? "체크한 항목을 정리 전에 검토할 수 있습니다." : model.message)
                    .font(.callout).lineLimit(2)
                Spacer()
                if !model.results.isEmpty {
                    Button("처리 결과") { model.showingResults = true }
                }
                if !model.moves.isEmpty {
                    Button("마지막 이동 복원") { model.undoMove() }
                }
                if !model.selection.isEmpty {
                    Button("선택 해제") { model.selection.removeAll() }
                }
                Button("선택한 \(model.selected.count)개 정리…") { model.preview = true }
                    .disabled(model.selected.isEmpty)
            }.disabled(model.busy)
        }
        .padding(22)
        .frame(minWidth: 750, idealWidth: 850, minHeight: 510, idealHeight: 620)
        .onAppear {
            if model.report.checked == 0 && model.report.warnings.isEmpty { model.refresh() }
        }
        .sheet(isPresented: $model.preview) { CleanupSheet(model: model, items: model.selected) }
        .background(ResultSheet(model: model))
        .alert(isPresented: Binding(get: { model.error != nil }, set: { _ in model.error = nil })) {
            Alert(title: Text("복원을 완료하지 못했습니다"), message: Text(model.error ?? "다시 검사해 주세요."),
                  dismissButton: .default(Text("확인")))
        }
    }
}

struct ResultSheet: View {
    @ObservedObject var model: Model
    @State private var changed = false

    var body: some View {
        Color.clear.sheet(isPresented: $model.showingResults) {
            VStack(alignment: .leading, spacing: 14) {
                Text("정리 결과").font(.title2.bold())
                ScrollView {
                    Text(verbatim: model.results.joined(separator: "\n\n"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.manualDeletes.isEmpty {
                    Text("Finder에서 남은 항목과 위치를 확인하세요. 삭제 도중 일부 파일만 지워졌을 수 있습니다.")
                    if changed {
                        Text("남은 항목의 위치나 내용이 변경되었습니다. 다시 검사해 주세요.")
                            .foregroundColor(.orange)
                    }
                    Button("Finder에서 확인") {
                        let scanner = Scanner()
                        guard model.manualDeletes.allSatisfy({ $0.canReveal(using: scanner) }) else {
                            changed = true
                            return
                        }
                        let urls = model.manualDeletes.map { URL(fileURLWithPath: $0.path) }
                        NSWorkspace.shared.activateFileViewerSelecting(urls)
                    }
                }
                Button("확인") { model.showingResults = false }.keyboardShortcut(.defaultAction)
            }.padding(22).frame(width: 590, height: 410)
                .onAppear { changed = false }
        }
    }
}

@main
struct GhostSweep: App {
    init() {
        let includeLoginRecords = CommandLine.arguments.contains("--scan-with-login")
        if includeLoginRecords || CommandLine.arguments.contains("--scan") {
            let scanner = Scanner()
            var report = scanner.scan()
            if includeLoginRecords {
                do {
                    report = try scanner.addingLoginRecords(to: report)
                } catch {
                    report.warnings.append(error.localizedDescription)
                }
            }
            for item in report.uniqueItems {
                print("[\(item.section.rawValue) / \(item.action.rawValue)] \(item.path)  \(item.reason)")
            }
            for warning in report.warnings { print("⚠ \(warning)") }
            print("Checked \(report.checked), found \(report.uniqueItems.count), warnings \(report.warnings.count)")
            exit(report.warnings.isEmpty ? 0 : 1)
        }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup { Dashboard() }
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
