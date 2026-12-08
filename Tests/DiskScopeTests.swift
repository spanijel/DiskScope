import Darwin
import Foundation
import XCTest
@testable import DiskScope

final class DiskScopeTests: XCTestCase {
    private var fixture: URL!

    override func setUpWithError() throws {
        fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskScope-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: fixture)
    }

    func testTotalsCapPackageHiddenFilesAndSkippedEntries() throws {
        let package = try folder("Example.app")
        let nested = try folder("Example.app/Contents")
        try write(1_000, to: nested.appendingPathComponent("member"))
        try write(7, to: package.appendingPathComponent(".hidden"))
        for size in 1...65 {
            try write(size, to: fixture.appendingPathComponent("file-\(size)"))
        }
        try FileManager.default.createSymbolicLink(
            at: fixture.appendingPathComponent("loop"), withDestinationURL: fixture
        )
        let denied = try folder("denied")
        try write(900, to: denied.appendingPathComponent("secret"))
        XCTAssertEqual(chmod(denied.path, 0), 0)
        defer { _ = chmod(denied.path, 0o700) }

        let scan = try FileScanner().scan(target(fixture)) { _ in }
        let summary = try XCTUnwrap(scan.folders[fixture])
        XCTAssertEqual(summary.bytes, 3_152)
        XCTAssertEqual(summary.fileCount, 67)
        XCTAssertEqual(summary.directFileCount, 65)
        XCTAssertEqual(summary.folders, [package])
        XCTAssertEqual(summary.largestFiles.map(\.bytes), (16...65).reversed().map(Int64.init))
        XCTAssertEqual(scan.rows(in: fixture).count, 51)
        XCTAssertEqual(scan.progress, ScanProgress(files: 67, folders: 3, bytes: 3_152, skipped: 2))
        XCTAssertThrowsError(try FileScanner().scan(target(denied)) { _ in })
    }

    func testShareUsesSameDriveCapacityAtEveryLevel() throws {
        let child = try folder("child")
        let grandchild = try folder("child/grandchild")
        let gibibyte = Int64(1 << 30)
        let file = grandchild.appendingPathComponent("sparse")
        try write(0, to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(528 * gibibyte))
        try handle.close()

        let scan = try FileScanner().scan(target(fixture, capacity: 2_048 * gibibyte)) { _ in }
        for directory in [fixture!, child, grandchild] {
            let row = try XCTUnwrap(scan.rows(in: directory).first)
            let fraction = try XCTUnwrap(scan.share(of: row.bytes))
            XCTAssertEqual(fraction, 0.2578125)
            let style = FloatingPointFormatStyle<Double>.Percent(locale: Locale(identifier: "en_US"))
            XCTAssertEqual(fraction.formatted(style.precision(.fractionLength(1))), "25.8%")
        }
        let unknown = try FileScanner().scan(target(fixture)) { _ in }
        XCTAssertNil(unknown.share(of: 528 * gibibyte))
        XCTAssertEqual(unknown.folders[fixture]?.bytes, 528 * gibibyte)
    }

    @MainActor
    func testCacheRescanCancelFailureAndReplacement() async throws {
        let first = try folder("A")
        let second = try folder("B")
        let nested = try folder("A/nested")
        let item = nested.appendingPathComponent("item")
        try write(10, to: item)
        try write(30, to: second.appendingPathComponent("item"))
        let a = volume(first, source: "device-A")
        let b = volume(second, source: "device-B")
        let replacement = volume(first, source: "replacement-A")
        let scanner = ControlledScanner()
        let model = BrowserModel(scanner: scanner)
        model.updateVolumes([a, b])

        model.selectVolume(a.id)
        try await waitForScan(model)
        let cached = try XCTUnwrap(model.result)
        XCTAssertEqual(cached.progress.bytes, 10)
        try write(20, to: item)
        model.selectVolume(b.id)
        try await waitForScan(model)
        XCTAssertEqual(model.result?.progress.bytes, 30)
        model.selectVolume(a.id)
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.result?.completed, cached.completed)
        model.navigate(to: nested)
        XCTAssertEqual(model.folder, nested)
        XCTAssertEqual(model.result?.folders[nested]?.bytes, 10)
        model.goUp()
        XCTAssertEqual(model.folder, first)

        model.rescan()
        try await waitForScan(model)
        XCTAssertEqual(model.result?.progress.bytes, 20)
        let rescanned = model.result?.completed
        try write(40, to: item)
        scanner.setMode(.pause)
        model.rescan()
        try await waitUntil { model.progress?.files == 999 }
        model.cancelScan()
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.result?.completed, rescanned)
        XCTAssertEqual(model.status, "Scan canceled. Showing the last completed scan.")

        scanner.setMode(.fail)
        model.rescan()
        try await waitForScan(model)
        XCTAssertEqual(model.result?.progress.bytes, 20)
        XCTAssertTrue(model.status?.contains("Showing the last completed scan.") == true)

        scanner.setMode(.normal)
        model.selectVolume(b.id)
        model.volumeDidUnmount(at: first.path)
        model.updateVolumes([a, b])
        model.selectVolume(a.id)
        XCTAssertNotNil(model.progress)
        try await waitForScan(model)
        XCTAssertEqual(model.result?.progress.bytes, 40)

        try write(50, to: item)
        model.updateVolumes([replacement, b])
        XCTAssertNil(model.result)
        model.selectVolume(replacement.id)
        XCTAssertNotNil(model.progress)
        try await waitForScan(model)
        XCTAssertEqual(model.result?.progress.bytes, 50)
    }

    @MainActor
    func testVolumeScansContinueInParallelAndCacheBackgroundCompletion() async throws {
        let first = try folder("A")
        let second = try folder("B")
        try write(10, to: first.appendingPathComponent("item"))
        try write(30, to: second.appendingPathComponent("item"))
        let a = volume(first, source: "device-A")
        let b = volume(second, source: "device-B")
        let scanner = ControlledScanner()
        scanner.setMode(.pause)
        defer {
            scanner.release(first)
            scanner.release(second)
        }
        let model = BrowserModel(scanner: scanner)
        model.updateVolumes([a, b])

        model.selectVolume(a.id)
        try await waitUntil { model.progress?.files == 999 }
        model.selectVolume(b.id)
        try await waitUntil { model.progress?.files == 999 }
        XCTAssertTrue(model.isScanning(a.id))
        XCTAssertTrue(model.isScanning(b.id))
        model.selectVolume(a.id)
        XCTAssertEqual(model.progress?.files, 999)
        XCTAssertEqual(scanner.startCount(for: first), 1)
        XCTAssertEqual(scanner.startCount(for: second), 1)

        model.selectVolume(b.id)
        model.cancelScan()
        XCTAssertTrue(model.isScanning(a.id))
        XCTAssertFalse(model.isScanning(b.id))
        model.selectVolume(a.id)
        model.selectVolume(b.id)
        try await waitUntil { scanner.startCount(for: second) == 2 }
        scanner.release(first)
        try await waitUntil { !model.isScanning(a.id) }
        XCTAssertEqual(model.selectedVolume, b.id)
        XCTAssertNil(model.result)
        XCTAssertTrue(model.isScanning(b.id))

        model.selectVolume(a.id)
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.result?.progress.bytes, 10)
        XCTAssertEqual(scanner.startCount(for: first), 1)
        model.volumeDidUnmount(at: second.path)
        XCTAssertFalse(model.isScanning(b.id))
        XCTAssertEqual(model.result?.progress.bytes, 10)
    }

    func testStartupDiscoveryUsesDarwinRootDataFlag() throws {
        let volumes = VolumeDiscovery.mounted()
        XCTAssertEqual(volumes.filter(\.isStartup).count, 1)
        if let data = MountRecord.current().first(where: \.isStartupData) {
            let startup = try XCTUnwrap(volumes.first(where: \.isStartup))
            XCTAssertEqual(startup.target?.title, "Startup Data")
            XCTAssertEqual(startup.target?.root.path, data.path)
            XCTAssertEqual(volumes.filter { $0.id.mountPath == data.path }.count, 1)
        }
        let chosen = VolumeDiscovery.folderTarget(for: fixture)
        XCTAssertEqual(chosen.root.path, fixture.path)
        XCTAssertEqual(chosen.capacity, try fixture.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity.map(Int64.init))
    }

    func testSSHInputValidation() {
        XCTAssertTrue(SSHScanner.validHost("myDesktop"))
        XCTAssertTrue(SSHScanner.validHost("linux-desktop.example"))
        for invalid in ["-F", "host another", "host;other", "someone@host", "host\n"] {
            XCTAssertFalse(SSHScanner.validHost(invalid))
        }
        XCTAssertTrue(SSHScanner.validPath("/data/path with ' quotes"))
        XCTAssertFalse(SSHScanner.validPath("../relative"))
        XCTAssertFalse(SSHScanner.validPath("/nul\0byte"))
    }

    func testLiveSSHDiscoveryAndScan() throws {
        guard let host = ProcessInfo.processInfo.environment["DISKSCOPE_TEST_SSH_HOST"],
              let path = ProcessInfo.processInfo.environment["DISKSCOPE_TEST_SSH_PATH"] else {
            throw XCTSkip("Set the remote host and folder environment variables to run the live SSH test.")
        }
        let volumes = try SSHScanner.discover(host)
        let root = try XCTUnwrap(volumes.first(where: { $0.id.mountPath == "/" }))
        XCTAssertEqual(root.id.sshHost, host)
        XCTAssertGreaterThan(root.capacity ?? 0, 0)
        XCTAssertNotNil(root.usedFraction)

        let target = try SSHScanner.folderTarget(path, host: host)
        let result = try SSHScanner().scan(target) { _ in }
        XCTAssertEqual(result.target.sshHost, host)
        XCTAssertEqual(result.target.root.path, path)
        XCTAssertGreaterThan(result.target.capacity ?? 0, 0)
        XCTAssertGreaterThan(result.progress.files, 0)
        XCTAssertEqual(result.folders[result.target.root]?.bytes, result.progress.bytes)
        XCTAssertEqual(result.folders[result.target.root]?.fileCount, result.progress.files)
        XCTAssertFalse(result.rows(in: result.target.root).isEmpty)
    }

    private func folder(_ path: String) throws -> URL {
        let url = fixture.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ size: Int, to url: URL) throws {
        try Data(repeating: 1, count: size).write(to: url)
    }

    private func target(_ root: URL, capacity: Int64? = nil) -> ScanTarget {
        ScanTarget(root: root, title: root.lastPathComponent, capacity: capacity)
    }

    private func volume(_ root: URL, source: String) -> MountedVolume {
        let id = VolumeID(mountPath: root.path, fileSystem: "fixture", source: source, uuid: nil, identifier: nil)
        return MountedVolume(
            id: id, name: root.lastPathComponent, capacity: 1_000, available: 800,
            target: ScanTarget(root: root, title: root.lastPathComponent, capacity: 1_000, volumeID: id),
            isStartup: false
        )
    }

    @MainActor
    private func waitForScan(_ model: BrowserModel) async throws {
        try await waitUntil { model.progress == nil }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !condition() {
            guard clock.now < deadline else {
                throw TestError.timeout
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum TestError: Error {
    case timeout
    case scanFailed
}

private final class ControlledScanner: Scanning, @unchecked Sendable {
    enum Mode {
        case normal
        case pause
        case fail
    }

    private let lock = NSLock()
    private var mode: Mode = .normal
    private var released: Set<URL> = []
    private var starts: [URL: Int] = [:]

    func setMode(_ mode: Mode) {
        lock.withLock { self.mode = mode }
    }

    func release(_ root: URL) {
        _ = lock.withLock { released.insert(root) }
    }

    func startCount(for root: URL) -> Int {
        lock.withLock { starts[root, default: 0] }
    }

    func scan(_ target: ScanTarget, progress: @Sendable (ScanProgress) -> Void) throws -> ScanResult {
        let mode = lock.withLock {
            starts[target.root, default: 0] += 1
            return self.mode
        }
        if mode == .fail {
            throw TestError.scanFailed
        }
        if mode == .pause {
            progress(ScanProgress(files: 999))
            while !lock.withLock({ released.contains(target.root) }) {
                try Task.checkCancellation()
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        return try FileScanner().scan(target, progress: progress)
    }
}
