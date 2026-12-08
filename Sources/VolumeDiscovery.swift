import Darwin
import Foundation

struct VolumeID: Hashable, Sendable {
    let mountPath: String
    let fileSystem: String
    let source: String
    let uuid: String?
    let identifier: Data?
    var sshHost: String? = nil
}

struct ScanTarget: Equatable, Sendable {
    let root: URL
    let title: String
    let capacity: Int64?
    var volumeID: VolumeID? = nil
    var sshHost: String? = nil
}

struct MountedVolume: Identifiable, Sendable {
    let id: VolumeID
    let name: String
    let capacity: Int64?
    let available: Int64?
    let target: ScanTarget?
    let isStartup: Bool
    var reportedUsedFraction: Double? = nil

    var usedFraction: Double? {
        if let reportedUsedFraction {
            return min(1, max(0, reportedUsedFraction))
        }
        guard let capacity, let available else {
            return nil
        }
        return Double(capacity - min(capacity, max(0, available))) / Double(capacity)
    }
}

struct MountRecord {
    let path: String
    let source: String
    let fileSystem: String
    let isStartupData: Bool

    static func current() -> [MountRecord] {
        var pointer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&pointer, MNT_NOWAIT)
        guard let pointer else {
            return []
        }
        defer { free(pointer) }
        return UnsafeBufferPointer(start: pointer, count: Int(count)).compactMap { entry in
            guard let path = string(entry.f_mntonname), let source = string(entry.f_mntfromname) else {
                return nil
            }
            return MountRecord(
                path: path,
                source: source,
                fileSystem: "\(entry.f_fsid.val.0):\(entry.f_fsid.val.1)",
                isStartupData: entry.f_flags_ext & UInt32(MNT_EXT_ROOT_DATA_VOL) != 0
            )
        }
    }

    private static func string<T>(_ value: T) -> String? {
        withUnsafeBytes(of: value) { bytes in
            String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8)
        }
    }
}

struct VolumeDiscovery {
    private static let keys: Set<URLResourceKey> = [
        .volumeNameKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey,
        .volumeIdentifierKey, .volumeUUIDStringKey
    ]

    static func mounted() -> [MountedVolume] {
        let records = MountRecord.current()
        let byPath = Dictionary(records.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
        let startupData = records.filter(\.isStartupData)
        let data = startupData.count == 1 ? startupData.first : nil
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let startup = volume(at: root, record: byPath["/"], startupData: data, isStartup: true)
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes
        ) ?? []
        let others = volumes.compactMap { url -> MountedVolume? in
            let path = url.standardizedFileURL.path
            guard path != "/", path != data?.path, path != "/System/Volumes/Data",
                  let record = byPath[path] else {
                return nil
            }
            return volume(at: url, record: record)
        }
        var seen: Set<VolumeID> = []
        return ([startup] + others.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            .filter { seen.insert($0.id).inserted }
    }

    static func folderTarget(for url: URL) -> ScanTarget {
        let root = url.resolvingSymlinksInPath().standardizedFileURL
        return ScanTarget(
            root: root,
            title: root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent,
            capacity: positive((try? root.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity)
        )
    }

    private static func volume(
        at url: URL, record: MountRecord?, startupData: MountRecord? = nil, isStartup: Bool = false
    ) -> MountedVolume {
        let rootInfo = try? url.resourceValues(forKeys: keys)
        let scope = startupData.map { URL(fileURLWithPath: $0.path, isDirectory: true) } ?? url
        let info = isStartup && startupData != nil ? try? scope.resourceValues(forKeys: keys) : rootInfo
        let mount = startupData ?? record
        let capacity = positive(info?.volumeTotalCapacity)
        let id = VolumeID(
            mountPath: scope.path,
            fileSystem: mount?.fileSystem ?? scope.path,
            source: mount?.source ?? scope.path,
            uuid: info?.volumeUUIDString,
            identifier: info?.volumeIdentifier as? Data
        )
        let name = rootInfo?.volumeName ?? (isStartup ? "Startup Disk" : url.lastPathComponent)
        let target = isStartup && startupData == nil ? nil : ScanTarget(
            root: scope, title: isStartup ? "Startup Data" : name, capacity: capacity, volumeID: id
        )
        return MountedVolume(
            id: id, name: name, capacity: capacity ?? positive(rootInfo?.volumeTotalCapacity),
            available: (info?.volumeAvailableCapacity ?? rootInfo?.volumeAvailableCapacity).map(Int64.init),
            target: target, isStartup: isStartup
        )
    }

    private static func positive(_ value: Int?) -> Int64? {
        guard let value, value > 0 else {
            return nil
        }
        return Int64(value)
    }
}
