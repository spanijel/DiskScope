import Darwin
import Foundation

struct ScanRow: Identifiable, Sendable {
    let url: URL
    let name: String
    let isFolder: Bool
    let bytes: Int64

    var id: URL { url }
    var type: String { isFolder ? "Folder" : "File" }
    var shareSortValue: Int64 { bytes }
}

struct FolderSummary: Sendable {
    var bytes: Int64 = 0
    var fileCount = 0
    var folders: [URL] = []
    var largestFiles: [ScanRow] = []
    var directFileCount = 0

    mutating func addFile(_ row: ScanRow) {
        bytes += row.bytes
        fileCount += 1
        directFileCount += 1
        if largestFiles.count == FileScanner.fileLimit, let last = largestFiles.last,
           !FileScanner.largestFirst(row, last) {
            return
        }
        let index = largestFiles.firstIndex { FileScanner.largestFirst(row, $0) } ?? largestFiles.endIndex
        largestFiles.insert(row, at: index)
        if largestFiles.count > FileScanner.fileLimit {
            largestFiles.removeLast()
        }
    }
}

struct ScanProgress: Decodable, Sendable, Equatable {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
    var skipped = 0
}

struct ScanResult: Sendable {
    let target: ScanTarget
    let folders: [URL: FolderSummary]
    let progress: ScanProgress
    let completed: Date

    func rows(in folder: URL) -> [ScanRow] {
        guard let summary = folders[folder] else {
            return []
        }
        return summary.folders.compactMap { url in
            folders[url].map { ScanRow(url: url, name: url.lastPathComponent, isFolder: true, bytes: $0.bytes) }
        } + summary.largestFiles
    }

    func share(of bytes: Int64) -> Double? {
        guard let capacity = target.capacity, capacity > 0 else {
            return nil
        }
        return Double(bytes) / Double(capacity)
    }
}

protocol Scanning: Sendable {
    func scan(_ target: ScanTarget, progress: @Sendable (ScanProgress) -> Void) throws -> ScanResult
}

struct FileScanner: Scanning {
    static let fileLimit = 50

    enum ScanError: LocalizedError {
        case unreadableRoot(String)

        var errorDescription: String? {
            switch self {
            case .unreadableRoot(let path):
                return "Cannot read \(path). Check its permissions or choose a different folder."
            }
        }
    }

    private struct FolderWork {
        let url: URL
        let parent: URL?
        let inode: ino_t
    }

    func scan(_ target: ScanTarget, progress onProgress: @Sendable (ScanProgress) -> Void) throws -> ScanResult {
        let root = target.root
        guard let rootStat = Self.metadata(at: root), rootStat.st_mode & S_IFMT == S_IFDIR else {
            throw ScanError.unreadableRoot(root.path)
        }
        let mountPaths = Set(MountRecord.current().map(\.path))
        let clock = ContinuousClock()
        var lastUpdate = clock.now
        var progress = ScanProgress()
        var folders: [URL: FolderSummary] = [:]
        var parents: [FolderWork] = []
        var pending = [FolderWork(url: root, parent: nil, inode: rootStat.st_ino)]

        func reportProgress() {
            let now = clock.now
            if now - lastUpdate >= .milliseconds(125) {
                onProgress(progress)
                lastUpdate = now
            }
        }

        while let work = pending.popLast() {
            try Task.checkCancellation()
            guard let directory = Self.openDirectory(work, device: rootStat.st_dev) else {
                if work.parent == nil {
                    throw ScanError.unreadableRoot(root.path)
                }
                progress.skipped += 1
                reportProgress()
                continue
            }
            defer { closedir(directory) }
            let descriptor = dirfd(directory)
            var readFailed = false
            var summary = FolderSummary()
            var children: [FolderWork] = []
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(directory) else {
                    readFailed = errno != 0
                    break
                }
                var filename = entry.pointee.d_name
                let name = withUnsafeBytes(of: &filename) { bytes in
                    bytes.baseAddress.map {
                        FileManager.default.string(
                            withFileSystemRepresentation: $0.assumingMemoryBound(to: CChar.self),
                            length: Int(entry.pointee.d_namlen)
                        )
                    }
                }
                guard let name else {
                    progress.skipped += 1
                    continue
                }
                guard name != ".", name != ".." else {
                    continue
                }
                defer { reportProgress() }
                var info = stat()
                let status = withUnsafeBytes(of: &filename) { bytes in
                    bytes.baseAddress.map {
                        fstatat(descriptor, $0.assumingMemoryBound(to: CChar.self), &info, AT_SYMLINK_NOFOLLOW)
                    } ?? -1
                }
                let url = work.url.appendingPathComponent(name, isDirectory: info.st_mode & S_IFMT == S_IFDIR)
                guard status == 0, !mountPaths.contains(url.path),
                      info.st_dev == rootStat.st_dev else {
                    progress.skipped += 1
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    children.append(FolderWork(url: url, parent: work.url, inode: info.st_ino))
                case S_IFREG:
                    let size = max(0, info.st_size)
                    summary.addFile(ScanRow(url: url, name: name, isFolder: false, bytes: size))
                    progress.bytes += size
                    progress.files += 1
                default:
                    progress.skipped += 1
                }
            }
            if readFailed {
                if work.parent == nil {
                    throw ScanError.unreadableRoot(root.path)
                }
                progress.skipped += 1
                if children.isEmpty && summary.directFileCount == 0 {
                    reportProgress()
                    continue
                }
            }
            pending.append(contentsOf: children)
            progress.folders += 1
            folders[work.url] = summary
            parents.append(work)
            reportProgress()
        }

        for work in parents.reversed() {
            try Task.checkCancellation()
            guard let parent = work.parent, let child = folders[work.url] else {
                continue
            }
            folders[parent]?.folders.append(work.url)
            folders[parent]?.bytes += child.bytes
            folders[parent]?.fileCount += child.fileCount
        }
        try Task.checkCancellation()
        onProgress(progress)
        return ScanResult(target: target, folders: folders, progress: progress, completed: Date())
    }

    private static func openDirectory(_ work: FolderWork, device: dev_t) -> UnsafeMutablePointer<DIR>? {
        let descriptor = work.url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else {
            return nil
        }
        var info = stat()
        if fstat(descriptor, &info) == 0, info.st_dev == device, info.st_ino == work.inode,
           let directory = fdopendir(descriptor) {
            return directory
        }
        close(descriptor)
        return nil
    }

    private static func metadata(at url: URL) -> stat? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) } ?? -1
        }
        return status == 0 ? info : nil
    }

    static func largestFirst(_ lhs: ScanRow, _ rhs: ScanRow) -> Bool {
        if lhs.bytes != rhs.bytes {
            return lhs.bytes > rhs.bytes
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
