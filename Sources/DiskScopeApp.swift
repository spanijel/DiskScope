import AppKit
import SwiftUI

@main
struct DiskScopeApp: App {
    var body: some Scene {
        Window("DiskScope", id: "disk-scope") {
            DiskScopeView()
        }
        .defaultSize(width: 1060, height: 680)
    }
}

struct DiskScopeView: View {
    private enum SSHDialog: String, Identifiable {
        case host, folder
        var id: Self { self }
    }

    @State private var model = BrowserModel()
    @State private var selectedRow: URL?
    @State private var sortOrder = [KeyPathComparator(\ScanRow.bytes, order: .reverse)]
    @State private var sshDialog: SSHDialog?
    @State private var hostInput = "myDesktop"
    @State private var remoteFolderInput = ""

    private let mint = Color(red: 0.22, green: 0.77, blue: 0.58)
    private var currentSummary: FolderSummary? { model.folder.flatMap { model.result?.folders[$0] } }
    private var rows: [ScanRow] {
        guard let folder = model.folder, let result = model.result else {
            return []
        }
        return result.rows(in: folder).sorted { left, right in
            for comparator in sortOrder {
                let order = comparator.compare(left, right)
                if order != .orderedSame {
                    return order == .orderedAscending
                }
            }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            detail
        }
        .frame(minWidth: 785, minHeight: 490)
        .toolbar {
            ToolbarItemGroup {
                Button("Up", systemImage: "arrow.up", action: model.goUp)
                    .disabled(model.folder == nil || model.folder == model.result?.target.root)
                Button("Scan Root", systemImage: "arrow.uturn.backward") {
                    if let root = model.result?.target.root {
                        model.navigate(to: root)
                    }
                }
                .disabled(model.folder == nil || model.folder == model.result?.target.root)
                if model.target?.sshHost != nil {
                    Button("Copy Remote Path", systemImage: "doc.on.doc") {
                        if let folder = model.folder {
                            copyPath(folder)
                        }
                    }
                    .disabled(model.folder == nil)
                } else {
                    Button("Open in Finder", systemImage: "folder", action: openInFinder)
                        .disabled(model.folder == nil)
                }
            }
            ToolbarItem {
                Button("Rescan", systemImage: "arrow.clockwise", action: model.rescan)
                    .disabled(model.target == nil || model.progress != nil)
            }
        }
        .task { await model.refreshVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            Task { await model.refreshVolumes() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { event in
            if let url = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                model.volumeDidUnmount(at: url.standardizedFileURL.path)
            }
            Task { await model.refreshVolumes() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in
            Task { await model.refreshVolumes() }
        }
        .onChange(of: model.folder) { _, _ in selectedRow = nil }
        .onChange(of: model.result?.completed) { _, _ in selectedRow = nil }
        .sheet(item: $sshDialog, content: sshSheet)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { model.selectedVolume },
                set: { id in
                    if let id {
                        model.selectVolume(id)
                    }
                }
            )) {
                Section("Volumes") {
                    ForEach(model.volumes) { volume in
                        volumeCard(volume)
                            .tag(volume.id)
                    }
                }
                if let host = model.sshHost {
                    Section("\(host) · SSH") {
                        if model.remoteLoading {
                            ProgressView("Reading remote volumes…").controlSize(.small)
                        }
                        ForEach(model.remoteVolumes) { volume in
                            volumeCard(volume)
                                .tag(volume.id)
                        }
                        if let status = model.remoteStatus {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                                .help(status)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Button("Choose Folder…", systemImage: "folder.badge.plus", action: chooseFolder)
                    .keyboardShortcut("o")
                if model.sshHost != nil {
                    Menu("SSH Host", systemImage: "network") {
                        Button("Choose Remote Folder…") {
                            sshDialog = .folder
                        }
                        Button("Connect to SSH Host…") {
                            sshDialog = .host
                        }
                        Button("Disconnect", action: model.disconnect)
                    }
                    .menuStyle(.borderlessButton)
                    .accessibilityIdentifier("ssh-actions")
                } else {
                    Button("Connect to SSH Host…", systemImage: "network") {
                        sshDialog = .host
                    }
                }
                Button("Refresh Volumes", systemImage: "arrow.clockwise") {
                    Task { await model.refreshVolumes() }
                    Task { await model.refreshRemoteVolumes() }
                }
                .disabled(model.refreshing || model.remoteLoading)
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
    }

    private func volumeCard(_ volume: MountedVolume) -> some View {
        let used = volume.usedFraction
        let usedPercentage = used?.formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(volume.name, systemImage: volume.isStartup ? "internaldrive" : "externaldrive")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if model.isScanning(volume.id) {
                    Spacer(minLength: 4)
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Scanning \(volume.name)")
                }
            }
            if let used, let usedPercentage {
                ProgressView(value: used)
                    .tint(mint)
                    .accessibilityLabel("Used space")
                    .accessibilityValue(usedPercentage)
            } else {
                Capsule().fill(.quaternary).frame(height: 4).accessibilityHidden(true)
            }
            Text(freeSpace(volume, usedPercentage: usedPercentage))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier(volume.id.sshHost != nil ? "ssh-volume" : volume.isStartup ? "startup-volume" : "mounted-volume")
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if let result = model.result, let folder = model.folder, let summary = currentSummary {
                header(result: result, folder: folder, summary: summary)
                Divider()
                resultsTable
                Divider()
                footer(result: result, summary: summary)
            } else if model.progress != nil {
                ContentUnavailableView("Scanning \(model.target?.title ?? "folder")", systemImage: "internaldrive")
            } else {
                ContentUnavailableView(
                    model.target == nil ? "Select a volume or folder" : "Scan unavailable",
                    systemImage: "internaldrive"
                )
            }
            if let progress = model.progress {
                scanStatus(progress)
            } else if let status = model.status {
                Divider()
                Label(status, systemImage: "info.circle")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .accessibilityIdentifier("scan-status")
            }
        }
        .navigationTitle("DiskScope")
    }

    private func header(result: ScanResult, folder: URL, summary: FolderSummary) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(folder == result.target.root ? result.target.title : folder.lastPathComponent)
                .font(.title2.weight(.semibold))
                .accessibilityIdentifier("folder-title")
            let path = result.target.sshHost.map { "\($0):\(folder.path)" } ?? folder.path
            Text(path)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
                .textSelection(.enabled)
            HStack(spacing: 24) {
                metric(byteString(summary.bytes), "Scanned size")
                metric(summary.fileCount.formatted(), "Files in folder tree")
                metric(summary.folders.count.formatted(), "Direct subfolders")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func metric(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.headline.monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var resultsTable: some View {
        Table(rows, selection: $selectedRow, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { row in
                Label(row.name, systemImage: row.isFolder ? "folder.fill" : "doc")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.name)
            }
            .width(min: 170, ideal: 340)
            TableColumn("Type", value: \.type).width(min: 65, ideal: 80)
            TableColumn("Size", value: \.bytes) { row in
                Text(byteString(row.bytes))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 90, ideal: 110)
            TableColumn("Share of Drive", value: \.shareSortValue) { row in
                Text(model.result?.share(of: row.bytes)?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 100, ideal: 115)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .accessibilityIdentifier("results-table")
        .contextMenu(forSelectionType: URL.self) { selection in
            if let url = selection.first {
                if model.target?.sshHost != nil {
                    Button("Copy Remote Path") { copyPath(url) }
                } else {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        } primaryAction: { selection in
            if let url = selection.first {
                activate(url)
            }
        }
        .onKeyPress(.return) {
            guard let selectedRow else {
                return .ignored
            }
            activate(selectedRow)
            return .handled
        }
    }

    private func footer(result: ScanResult, summary: FolderSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(result.target.capacity.map { "Drive capacity \(byteString($0))" } ?? "Drive capacity unavailable")
                Spacer()
                Text("Last scan \(result.completed.formatted(date: .abbreviated, time: .shortened))")
            }
            if summary.directFileCount > FileScanner.fileLimit {
                Text("Showing the \(FileScanner.fileLimit) largest of \(summary.directFileCount.formatted()) direct files.")
            }
            if result.progress.skipped > 0 {
                Text("\(result.progress.skipped.formatted()) skipped in the scan")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func scanStatus(_ progress: ScanProgress) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityLabel("Scan in progress")
                VStack(alignment: .leading, spacing: 3) {
                    if model.result != nil {
                        Text("Scanning \(model.target?.title ?? "folder")…").font(.callout.weight(.medium))
                    }
                    Text("\(progress.files.formatted()) files  ·  \(progress.folders.formatted()) folders  ·  \(byteString(progress.bytes))  ·  \(progress.skipped.formatted()) skipped")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel Scan", action: model.cancelScan)
            }
            .padding(12)
        }
    }

    private func activate(_ url: URL) {
        if model.result?.folders[url] != nil {
            model.navigate(to: url)
        } else {
            if model.target?.sshHost != nil {
                copyPath(url)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Scan"
        panel.prompt = "Scan"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            model.selectFolder(VolumeDiscovery.folderTarget(for: url))
        }
    }

    private func openInFinder() {
        if let folder = model.folder {
            NSWorkspace.shared.open(folder)
        }
    }

    private func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    private func sshSheet(_ dialog: SSHDialog) -> some View {
        let isHost = dialog == .host
        let host = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 13) {
            Text(isHost ? "Connect to SSH Host" : "Choose Remote Folder").font(.headline)
            if isHost {
                TextField("SSH host or alias", text: $hostInput, prompt: Text("myDesktop"))
                    .accessibilityIdentifier("ssh-host-input")
            } else {
                TextField("Absolute folder path", text: $remoteFolderInput, prompt: Text("/path/to/folder"))
                    .accessibilityIdentifier("ssh-folder-input")
            }
            HStack {
                Spacer()
                Button("Cancel") { sshDialog = nil }.keyboardShortcut(.cancelAction)
                Button(isHost ? "Connect" : "Scan") {
                    sshDialog = nil
                    if isHost {
                        Task { await model.connect(to: host) }
                    } else if let host = model.sshHost,
                              let target = try? SSHScanner.folderTarget(remoteFolderInput, host: host) {
                        model.selectFolder(target)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isHost ? !SSHScanner.validHost(host) : !SSHScanner.validPath(remoteFolderInput))
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func freeSpace(_ volume: MountedVolume, usedPercentage: String?) -> String {
        guard let capacity = volume.capacity, let available = volume.available else {
            return "Capacity unavailable"
        }
        let usage = usedPercentage.map { " (\($0))" } ?? ""
        return "\(byteString(max(0, available))) free out of \(byteString(capacity))\(usage)"
    }

    private func byteString(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .binary, spellsOutZero: false))
    }
}
