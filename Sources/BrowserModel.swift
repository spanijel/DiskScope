import Foundation
import Observation

@MainActor
@Observable
final class BrowserModel {
    private struct ActiveScan {
        let id: UUID
        let worker: Task<ScanResult, Error>
        var progress = ScanProgress()
    }

    private(set) var volumes: [MountedVolume] = []
    private(set) var selectedVolume: VolumeID?
    private(set) var target: ScanTarget?
    private(set) var result: ScanResult?
    private(set) var folder: URL?
    private(set) var status: String?
    private(set) var refreshing = false
    private(set) var sshHost: String?
    private(set) var remoteVolumes: [MountedVolume] = []
    private(set) var remoteLoading = false
    private(set) var remoteStatus: String?
    private var activeScans: [VolumeID?: ActiveScan] = [:]

    var progress: ScanProgress? {
        activeScans[target?.volumeID]?.progress
    }

    @ObservationIgnored private let scanner: any Scanning
    @ObservationIgnored private var cache: [VolumeID: ScanResult] = [:]
    @ObservationIgnored private var refreshID: UUID?
    @ObservationIgnored private var remoteRefreshID: UUID?
    @ObservationIgnored private var remoteRefresh: Task<[MountedVolume], Error>?

    init(scanner: any Scanning = FileScanner()) {
        self.scanner = scanner
    }

    func refreshVolumes() async {
        let id = UUID()
        refreshID = id
        refreshing = true
        let discovered = await Task.detached(priority: .userInitiated) { VolumeDiscovery.mounted() }.value
        guard refreshID == id else {
            return
        }
        refreshing = false
        updateVolumes(discovered)
    }

    func updateVolumes(_ discovered: [MountedVolume]) {
        volumes = discovered
        pruneCache()
    }

    func connect(to host: String) async {
        if sshHost != host {
            disconnect()
            sshHost = host
        }
        await refreshRemoteVolumes()
    }

    func refreshRemoteVolumes() async {
        guard let sshHost else {
            return
        }
        remoteRefresh?.cancel()
        let id = UUID()
        remoteRefreshID = id
        remoteLoading = true
        remoteStatus = nil
        let request = Task.detached(priority: .userInitiated) { try SSHScanner.discover(sshHost) }
        remoteRefresh = request
        let outcome = await request.result
        guard remoteRefreshID == id else {
            return
        }
        remoteRefresh = nil
        remoteLoading = false
        switch outcome {
        case .success(let volumes):
            remoteVolumes = volumes
            pruneCache()
            if volumes.isEmpty {
                remoteStatus = "No drives found on this host."
            }
        case .failure(let error):
            remoteStatus = error.localizedDescription
        }
    }

    func disconnect() {
        remoteRefreshID = nil
        remoteRefresh?.cancel()
        remoteRefresh = nil
        remoteLoading = false
        remoteStatus = nil
        remoteVolumes = []
        sshHost = nil
        if target?.sshHost != nil {
            clearSelection("SSH host disconnected.")
        }
        pruneCache()
    }

    private func pruneCache() {
        let mountedIDs = Set((volumes + remoteVolumes).map(\.id))
        cache = cache.filter { mountedIDs.contains($0.key) }
        for volume in activeScans.keys.compactMap({ $0 }) where !mountedIDs.contains(volume) {
            stopScan(for: volume)
        }
        if let selectedVolume, !mountedIDs.contains(selectedVolume) {
            clearSelection("The selected volume is no longer mounted.")
        }
    }

    func volumeDidUnmount(at path: String) {
        refreshID = nil
        refreshing = false
        let wasSelected = selectedVolume?.sshHost == nil && selectedVolume?.mountPath == path
        volumes.removeAll { $0.id.mountPath == path }
        pruneCache()
        if wasSelected {
            status = "The selected volume was unmounted."
        }
    }

    func isScanning(_ volume: VolumeID) -> Bool {
        activeScans[volume] != nil
    }

    func selectVolume(_ id: VolumeID) {
        guard let volume = (volumes + remoteVolumes).first(where: { $0.id == id }), selectedVolume != id else {
            return
        }
        stopScan(for: nil)
        selectedVolume = id
        target = volume.target
        result = cache[id]
        folder = result?.target.root
        status = nil
        if let target {
            if result == nil {
                startScan(target)
            } else if target.sshHost != nil && !remoteLoading {
                Task { await refreshRemoteVolumes() }
            }
        } else {
            status = "Startup Data could not be identified. Choose a folder to scan."
        }
    }

    func selectFolder(_ target: ScanTarget) {
        stopScan(for: nil)
        selectedVolume = nil
        self.target = target
        result = nil
        folder = nil
        status = nil
        startScan(target)
    }

    func rescan() {
        guard progress == nil, let target else {
            return
        }
        let currentTarget = (volumes + remoteVolumes).first { $0.id == target.volumeID }?.target ?? target
        startScan(currentTarget)
    }

    func cancelScan() {
        guard progress != nil else {
            return
        }
        stopScan(for: target?.volumeID)
        let suffix = result == nil ? "" : " Showing the last completed scan."
        status = "Scan canceled." + suffix
    }

    func navigate(to url: URL) {
        guard result?.folders[url] != nil else {
            return
        }
        folder = url
    }

    func goUp() {
        guard let folder, folder != result?.target.root else {
            return
        }
        navigate(to: folder.deletingLastPathComponent().standardizedFileURL)
    }

    private func clearSelection(_ message: String) {
        stopScan(for: target?.volumeID)
        selectedVolume = nil
        target = nil
        result = nil
        folder = nil
        status = message
    }

    private func startScan(_ target: ScanTarget) {
        let volume = target.volumeID
        guard activeScans[volume] == nil else {
            return
        }
        let id = UUID()
        self.target = target
        status = nil
        let report: @Sendable (ScanProgress) -> Void = { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, self.activeScans[volume]?.id == id else {
                    return
                }
                self.activeScans[volume]?.progress = update
            }
        }
        let scanner: any Scanning = target.sshHost == nil ? scanner : SSHScanner()
        let worker = Task.detached(priority: .userInitiated) { try scanner.scan(target, progress: report) }
        activeScans[volume] = ActiveScan(id: id, worker: worker)
        Task { [weak self] in
            let outcome = await worker.result
            guard let self, self.activeScans[volume]?.id == id else {
                return
            }
            self.activeScans[volume] = nil
            let isSelected = self.target?.volumeID == volume
            switch outcome {
            case .success(let completed):
                if let volume {
                    self.cache[volume] = completed
                }
                guard isSelected else {
                    return
                }
                self.result = completed
                self.target = completed.target
                if self.folder.flatMap({ completed.folders[$0] }) == nil {
                    self.folder = completed.target.root
                }
            case .failure(let error):
                if let sshError = error as? SSHScanner.Failure, case .volumeChanged = sshError,
                   let volume {
                    self.remoteVolumes.removeAll { $0.id == volume }
                    self.pruneCache()
                    if isSelected {
                        self.status = error.localizedDescription
                    }
                    return
                }
                guard isSelected else {
                    return
                }
                let suffix = self.result == nil ? "" : " Showing the last completed scan."
                self.status = error.localizedDescription + suffix
            }
        }
    }

    private func stopScan(for volume: VolumeID?) {
        activeScans.removeValue(forKey: volume)?.worker.cancel()
    }
}
