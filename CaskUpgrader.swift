// Cask Upgrader
// A small macOS app that runs `brew upgrade --cask --greedy` and shows live progress.
//
// Build with ./build.sh (needs the Xcode Command Line Tools, which Homebrew already requires).

import SwiftUI
import AppKit

// MARK: - Model types

enum CaskState: Equatable {
    case pending, running, done, failed, skipped
}

struct CaskRow: Identifiable, Equatable {
    let name: String
    let installed: String
    let latest: String
    var selected: Bool = true
    var state: CaskState = .pending
    var id: String { name }
    /// Short token, e.g. "firefox" for "homebrew/cask/firefox".
    var token: String { name.split(separator: "/").last.map(String.init) ?? name }
    /// Casks with version "latest" (many fonts) have no version number, so
    /// `brew outdated --greedy` lists them every time, even right after an upgrade.
    var noVersionInfo: Bool { latest == "latest" }
}

enum LogKind { case command, normal, info, success, error }

struct LogLine: Identifiable {
    let id: Int
    let text: String
    let kind: LogKind

    var color: Color {
        switch kind {
        case .command: return .accentColor
        case .normal:  return .primary
        case .info:    return .secondary
        case .success: return .green
        case .error:   return .red
        }
    }
}

enum Phase: Equatable { case idle, checking, ready, upgrading, finished }

/// Decodes the casks part of `brew outdated --cask --greedy --json=v2`.
private struct OutdatedJSON: Decodable {
    struct Cask: Decodable {
        let name: String
        let installed: String
        let current: String

        enum CodingKeys: String, CodingKey { case name, installed_versions, current_version }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            // installed_versions is an array in current Homebrew; accept a plain string too.
            if let list = try? c.decode([String].self, forKey: .installed_versions) {
                installed = list.joined(separator: ", ")
            } else {
                installed = (try? c.decode(String.self, forKey: .installed_versions)) ?? "?"
            }
            current = (try? c.decode(String.self, forKey: .current_version)) ?? "?"
        }
    }
    let casks: [Cask]
}

// MARK: - The engine that talks to Homebrew

final class Upgrader: ObservableObject {
    @Published var casks: [CaskRow] = []
    @Published var logLines: [LogLine] = []
    @Published var phase: Phase = .idle
    @Published var statusText = "Press “Check for updates” to see which apps can be upgraded."
    @Published var activity = ""           // e.g. a download percentage
    @Published var runUpdateFirst = true
    @Published var summary: String?
    @Published var summaryIsError = false

    let brewPath: String?
    private var process: Process?
    private var stopRequested = false
    private var nextLogID = 0
    private var buffers: [Int: Data] = [:]
    private var errorSinceCurrentStarted = false
    private var startedAt = Date()
    private let maxLogLines = 8000

    init() {
        let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        brewPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var isBusy: Bool { phase == .checking || phase == .upgrading }
    var selectedCount: Int { casks.filter(\.selected).count }
    var finishedCount: Int { casks.filter { $0.selected && ($0.state == .done || $0.state == .failed || $0.state == .skipped) }.count }
    var currentCask: String? { casks.first { $0.state == .running }?.token }
    var versionedCasks: Binding<[CaskRow]> { binding(noVersionInfo: false) }
    var unversionedCasks: Binding<[CaskRow]> { binding(noVersionInfo: true) }
    var hasUnversioned: Bool { casks.contains(where: \.noVersionInfo) }

    /// A binding to one group of the list (with or without version info) that writes back into `casks`.
    private func binding(noVersionInfo: Bool) -> Binding<[CaskRow]> {
        Binding(
            get: { self.casks.filter { $0.noVersionInfo == noVersionInfo } },
            set: { updated in
                for row in updated {
                    if let i = self.casks.firstIndex(where: { $0.id == row.id }) { self.casks[i] = row }
                }
            }
        )
    }

    // MARK: Public actions

    func check() {
        guard brewPath != nil, !isBusy else { return }
        phase = .checking
        summary = nil
        casks = []
        activity = ""
        stopRequested = false
        if runUpdateFirst {
            statusText = "Refreshing Homebrew (brew update)…"
            runBrew(["update"]) { [weak self] status, _ in
                guard let self else { return }
                if self.stopRequested { self.finishStopped(); return }
                if status != 0 {
                    self.log("brew update exited with code \(status); continuing with the local package list.", .info)
                }
                self.listOutdated()
            }
        } else {
            listOutdated()
        }
    }

    func upgrade() {
        guard brewPath != nil, !isBusy, selectedCount > 0 else { return }
        phase = .upgrading
        summary = nil
        activity = ""
        stopRequested = false
        errorSinceCurrentStarted = false
        startedAt = Date()
        for i in casks.indices { casks[i].state = casks[i].selected ? .pending : .skipped }

        // Always name the ticked casks, so brew upgrades exactly what the list shows
        // (this is `brew upgrade --cask --greedy` limited to the casks you chose).
        let args = ["upgrade", "--cask", "--greedy"] + casks.filter(\.selected).map(\.name)
        statusText = "Upgrading \(selectedCount) app\(selectedCount == 1 ? "" : "s")…"
        runBrew(args) { [weak self] status, _ in
            self?.upgradeFinished(status: status)
        }
    }

    func stop() {
        guard let p = process, p.isRunning else { return }
        stopRequested = true
        log("Stop requested. Asking Homebrew to stop after a clean interrupt…", .info)
        p.interrupt() // SIGINT, like pressing Ctrl-C in Terminal
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak p] in
            if let p, p.isRunning { p.terminate() }
        }
    }

    func copyLog() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logLines.map(\.text).joined(separator: "\n"), forType: .string)
    }

    func revealLogFolder() {
        NSWorkspace.shared.open(logFolder)
    }

    /// Ticks or unticks all casks that have a real version number.
    /// Casks without version info are left alone, so "All" never pulls in the always-outdated fonts.
    func selectAll(_ on: Bool) {
        for i in casks.indices where !casks[i].noVersionInfo { casks[i].selected = on }
    }

    // MARK: Steps

    private func listOutdated() {
        statusText = "Looking for outdated casks (including auto-updating ones)…"
        runBrew(["outdated", "--cask", "--greedy", "--json=v2"], captureStdout: true) { [weak self] status, output in
            guard let self else { return }
            if self.stopRequested { self.finishStopped(); return }
            guard status == 0 else {
                self.phase = .idle
                self.statusText = "Could not list outdated casks (exit code \(status)). See the log below."
                return
            }
            do {
                let parsed = try JSONDecoder().decode(OutdatedJSON.self, from: output)
                self.casks = parsed.casks
                    .map { c -> CaskRow in
                        var row = CaskRow(name: c.name, installed: c.installed, latest: c.current)
                        row.selected = !row.noVersionInfo   // fonts etc. start unticked
                        return row
                    }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                self.phase = .ready
                let real = self.casks.filter { !$0.noVersionInfo }.count
                let other = self.casks.count - real
                if self.casks.isEmpty {
                    self.statusText = "Everything is up to date. Nothing to upgrade."
                    self.log("No outdated casks found.", .success)
                } else {
                    var text = real == 0
                        ? "Everything with a version number is up to date."
                        : "\(real) app\(real == 1 ? "" : "s") can be upgraded. Untick any you want to skip, then press Upgrade."
                    if other > 0 {
                        text += " \(other) cask\(other == 1 ? "" : "s") without version info (usually fonts) are listed separately and unticked."
                    }
                    self.statusText = text
                    for c in self.casks { self.log("  \(c.name): \(c.installed) → \(c.latest)", .info) }
                }
            } catch {
                self.phase = .idle
                self.statusText = "Homebrew answered in an unexpected format."
                self.log("Could not read brew's JSON: \(error.localizedDescription)", .error)
                self.log(String(decoding: output, as: UTF8.self), .normal)
            }
        }
    }

    private func upgradeFinished(status: Int32) {
        activity = ""
        // Anything still marked running or pending gets a final state from the exit code.
        for i in casks.indices where casks[i].state == .running || casks[i].state == .pending {
            if stopRequested {
                casks[i].state = casks[i].state == .running ? .failed : .skipped
            } else if status == 0 {
                casks[i].state = .done
            } else {
                casks[i].state = casks[i].state == .running ? .failed : .skipped
            }
        }
        let ok = casks.filter { $0.state == .done }.count
        let bad = casks.filter { $0.state == .failed }
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let time = elapsed >= 60 ? "\(elapsed / 60) min \(elapsed % 60) s" : "\(elapsed) s"

        phase = .finished
        if stopRequested {
            summary = "Stopped after \(time). \(ok) upgraded, \(bad.count) interrupted."
            summaryIsError = true
        } else if bad.isEmpty && status == 0 {
            summary = "Done in \(time). \(ok) app\(ok == 1 ? "" : "s") upgraded successfully."
            summaryIsError = false
        } else {
            let names = bad.map(\.token).joined(separator: ", ")
            summary = "Finished in \(time) with problems. \(ok) upgraded, \(bad.count) failed\(names.isEmpty ? "" : ": \(names)"). Exit code \(status)."
            summaryIsError = true
        }
        statusText = "Upgrade finished. Press “Check for updates” to confirm everything is current."
        log(summary ?? "", summaryIsError ? .error : .success)
        saveLog()
        NSApp.requestUserAttention(.informationalRequest)
        runFinished()
    }

    /// Called when a run ends; lets a pending "Stop and quit" finish.
    var onRunFinished: (() -> Void)?
    private func runFinished() {
        let callback = onRunFinished
        onRunFinished = nil
        callback?()
    }

    private func finishStopped() {
        phase = .idle
        statusText = "Stopped."
        runFinished()
    }

    // MARK: Output parsing

    private func handle(line raw: String, stream: Int) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return }

        let kind: LogKind
        if line.hasPrefix("Error:") || line.hasPrefix("error:") { kind = .error }
        else if line.hasPrefix("==>") { kind = .command }
        else if line.contains("successfully upgraded") || line.hasPrefix("🍺") { kind = .success }
        else if line.hasPrefix("Warning:") { kind = .info }
        else { kind = .normal }
        log(line, kind)

        guard phase == .upgrading else { return }

        if line.hasPrefix("==> Upgrading ") {
            let rest = line.dropFirst("==> Upgrading ".count)
            let word = rest.split(separator: " ").first.map(String.init) ?? ""
            if let idx = indexOf(token: word) {
                // A new cask starts: close the previous one.
                for i in casks.indices where casks[i].state == .running {
                    casks[i].state = errorSinceCurrentStarted ? .failed : .done
                }
                casks[idx].state = .running
                errorSinceCurrentStarted = false
                activity = "Working on \(casks[idx].token)…"
            }
        } else if line.contains("was successfully upgraded") {
            // "🍺  firefox was successfully upgraded!"
            let words = line.split(separator: " ").map(String.init)
            if let wasIdx = words.firstIndex(of: "was"), wasIdx > 0, let idx = indexOf(token: words[wasIdx - 1]) {
                casks[idx].state = .done
            }
            activity = ""
        } else if kind == .error {
            // "Error: firefox: something went wrong" names the cask directly.
            let afterPrefix = line.dropFirst("Error:".count).trimmingCharacters(in: .whitespaces)
            if let token = afterPrefix.split(separator: ":").first.map(String.init), let idx = indexOf(token: token) {
                if casks[idx].state == .running { errorSinceCurrentStarted = true }
                casks[idx].state = .failed
            } else {
                errorSinceCurrentStarted = true
            }
        } else if line.hasPrefix("Warning: Not upgrading ") {
            // "Warning: Not upgrading firefox, the latest version is already installed"
            let rest = line.dropFirst("Warning: Not upgrading ".count)
            if let token = rest.split(separator: ",").first.map(String.init), let idx = indexOf(token: token) {
                casks[idx].state = .skipped
            }
        } else if line.hasPrefix("==> Fetching") || line.hasPrefix("==> Downloading") || line.hasPrefix("==> Installing") || line.hasPrefix("==> Moving") || line.hasPrefix("==> Removing") || line.hasPrefix("==> Backing") || line.hasPrefix("==> Purging") {
            activity = String(line.dropFirst(4))
        }
    }

    private func indexOf(token: String) -> Int? {
        let t = token.trimmingCharacters(in: CharacterSet(charactersIn: " :!.,"))
        return casks.firstIndex { $0.token == t || $0.name == t }
    }

    // MARK: Logging

    private func log(_ text: String, _ kind: LogKind) {
        logLines.append(LogLine(id: nextLogID, text: text, kind: kind))
        nextLogID += 1
        if logLines.count > maxLogLines { logLines.removeFirst(logLines.count - maxLogLines) }
    }

    private var logFolder: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CaskUpgrader", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func saveLog() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let file = logFolder.appendingPathComponent("upgrade_\(f.string(from: Date())).log")
        try? logLines.map(\.text).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: Process plumbing

    private func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let brewDir = (brewPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }) ?? "/opt/homebrew/bin"
        env["PATH"] = "\(brewDir):/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        // We run `brew update` ourselves (optional), so don't let upgrade auto-update in the middle.
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env.removeValue(forKey: "HOMEBREW_COLOR")
        // Casks that need an admin password call `sudo`. When SUDO_ASKPASS is set,
        // Homebrew runs `sudo -A`, which calls this helper to show a password dialog.
        if let askpass = Bundle.main.path(forResource: "askpass", ofType: "sh") {
            env["SUDO_ASKPASS"] = askpass
        }
        return env
    }

    /// Runs brew with the given arguments, streaming output into the log.
    /// If captureStdout is true, stdout is collected and returned instead of logged.
    private func runBrew(_ args: [String], captureStdout: Bool = false, completion: @escaping (Int32, Data) -> Void) {
        guard let brew = brewPath else { return }
        log("$ brew " + args.joined(separator: " "), .command)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: brew)
        p.arguments = args
        p.environment = environment()
        p.standardInput = FileHandle.nullDevice
        // While streaming, stdout and stderr share one pipe so lines stay in the order brew printed them.
        // When capturing JSON, stderr gets its own pipe so it can't corrupt the JSON.
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = captureStdout ? err : out

        var captured = Data()
        let group = DispatchGroup()
        buffers = [:]

        func pump(_ handle: FileHandle, stream: Int) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    DispatchQueue.main.async {
                        if captureStdout && stream == 1 {
                            captured.append(chunk)
                        } else {
                            self.ingest(chunk, stream: stream)
                        }
                    }
                }
                DispatchQueue.main.async { self.flush(stream: stream) }
                group.leave()
            }
        }

        group.enter()
        p.terminationHandler = { _ in group.leave() }

        do {
            try p.run()
        } catch {
            log("Could not start brew: \(error.localizedDescription)", .error)
            phase = .idle
            statusText = "Could not start Homebrew. See the log below."
            runFinished()
            return
        }
        process = p
        pump(out.fileHandleForReading, stream: 1)
        if captureStdout { pump(err.fileHandleForReading, stream: 2) }

        group.notify(queue: .main) {
            self.process = nil
            completion(p.terminationStatus, captured)
        }
    }

    /// Splits raw bytes into lines on \n or \r (progress bars use \r), keeping partial lines buffered.
    private func ingest(_ chunk: Data, stream: Int) {
        var buf = buffers[stream] ?? Data()
        buf.append(chunk)
        while let cut = buf.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = buf[buf.startIndex..<cut]
            buf = Data(buf[buf.index(after: cut)...])
            handle(line: String(decoding: lineData, as: UTF8.self), stream: stream)
        }
        buffers[stream] = buf
    }

    private func flush(stream: Int) {
        if let rest = buffers[stream], !rest.isEmpty {
            handle(line: String(decoding: rest, as: UTF8.self), stream: stream)
        }
        buffers[stream] = Data()
    }
}

// MARK: - User interface

struct ContentView: View {
    @EnvironmentObject var model: Upgrader

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.brewPath == nil {
                notFound
            } else {
                controls
                progress
                VSplitView {
                    caskList.frame(minHeight: 140)
                    logView.frame(minHeight: 140)
                }
            }
        }
        .padding(16)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "shippingbox.circle.fill").font(.largeTitle).foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cask Upgrader").font(.title2).bold()
                Text(model.brewPath.map { "Using \($0)" } ?? "Homebrew not found")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private var notFound: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Homebrew was not found in /opt/homebrew/bin or /usr/local/bin.").bold()
            Text("Install it from brew.sh, then reopen this app.")
            Link("Open brew.sh", destination: URL(string: "https://brew.sh")!)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                model.check()
            } label: {
                Label("Check for updates", systemImage: "arrow.clockwise")
            }
            .disabled(model.isBusy)
            .keyboardShortcut("r", modifiers: .command)

            Button {
                model.upgrade()
            } label: {
                Label(model.selectedCount == 0
                        ? "Nothing to upgrade"
                        : "Upgrade \(model.selectedCount) app\(model.selectedCount == 1 ? "" : "s")",
                      systemImage: model.selectedCount == 0 ? "checkmark.circle" : "arrow.up.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isBusy || model.phase != .ready || model.selectedCount == 0)
            .keyboardShortcut(.defaultAction)

            if model.isBusy {
                Button(role: .destructive) { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }
            }

            Spacer()
            Toggle("Run brew update first", isOn: $model.runUpdateFirst)
                .toggleStyle(.checkbox)
                .disabled(model.isBusy)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.statusText).font(.callout)
            if model.phase == .checking {
                ProgressView().progressViewStyle(.linear)
            } else if model.phase == .upgrading || model.phase == .finished {
                let total = max(model.selectedCount, 1)
                ProgressView(value: Double(model.finishedCount), total: Double(total)) {
                    HStack {
                        Text("\(model.finishedCount) of \(model.selectedCount)").monospacedDigit().bold()
                        if let current = model.currentCask { Text("· upgrading \(current)") }
                        Spacer()
                        Text(model.activity).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.callout)
                }
            }
            if let s = model.summary {
                Label(s, systemImage: model.summaryIsError ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .foregroundColor(model.summaryIsError ? .orange : .green)
                    .font(.callout.bold())
            }
        }
    }

    private var caskList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Outdated casks").font(.headline)
                Spacer()
                if !model.casks.isEmpty && model.phase == .ready {
                    Button("All") { model.selectAll(true) }.buttonStyle(.link)
                    Button("None") { model.selectAll(false) }.buttonStyle(.link)
                }
            }
            List {
                if model.casks.isEmpty {
                    Text(model.phase == .ready ? "Nothing to upgrade." : "No list yet.")
                        .foregroundColor(.secondary)
                }
                ForEach(model.versionedCasks) { $cask in
                    CaskRowView(cask: $cask, editable: model.phase == .ready)
                }
                if model.hasUnversioned {
                    Section {
                        ForEach(model.unversionedCasks) { $cask in
                            CaskRowView(cask: $cask, editable: model.phase == .ready)
                        }
                    } header: {
                        Text("No version info (brew always lists these; tick to reinstall)")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
        }
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Log").font(.headline)
                Spacer()
                Button("Copy log") { model.copyLog() }.buttonStyle(.link)
                Button("Open log folder") { model.revealLogFolder() }.buttonStyle(.link)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(model.logLines) { line in
                            Text(line.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(line.color)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(6)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: model.logLines.last?.id) { _ in
                    if let last = model.logLines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }
}

struct CaskRowView: View {
    @Binding var cask: CaskRow
    let editable: Bool

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: $cask.selected)
                .labelsHidden()
                .disabled(!editable)
            StateIcon(state: cask.state, selected: cask.selected)
            Text(cask.token).fontWeight(.medium)
            Spacer()
            Text(cask.noVersionInfo ? "no version number" : "\(cask.installed)  →  \(cask.latest)")
                .font(.callout.monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct StateIcon: View {
    let state: CaskState
    let selected: Bool

    var body: some View {
        Group {
            switch state {
            case .pending: Image(systemName: selected ? "circle" : "minus.circle").foregroundColor(.secondary)
            case .running: ProgressView().controlSize(.small)
            case .done:    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            case .failed:  Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
            case .skipped: Image(systemName: "minus.circle").foregroundColor(.secondary)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: - App entry point

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: Upgrader?

    // Closing the window mid-upgrade must not quit (or leave a windowless app); the alert below handles quitting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !(model?.isBusy ?? false) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "An upgrade is still running"
        alert.informativeText = "Quitting now stops Homebrew mid-way, which can leave an app half-updated. Quit anyway?"
        alert.addButton(withTitle: "Keep running")
        alert.addButton(withTitle: "Stop and quit")
        if alert.runModal() == .alertSecondButtonReturn {
            // Wait for brew to stop cleanly (the log gets saved), then quit.
            model.onRunFinished = { NSApp.reply(toApplicationShouldTerminate: true) }
            model.stop()
            return .terminateLater
        }
        return .terminateCancel
    }
}

@main
struct CaskUpgraderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Upgrader()

    var body: some Scene {
        WindowGroup("Cask Upgrader") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 720, minHeight: 560)
                .onAppear {
                    delegate.model = model
                    model.check()
                }
        }
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
