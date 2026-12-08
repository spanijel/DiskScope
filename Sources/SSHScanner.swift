import Darwin
import Foundation

struct SSHScanner: Scanning {
    enum Failure: LocalizedError {
        case invalidHost
        case unsupportedPath
        case helperMissing
        case invalidResponse
        case volumeChanged
        case connection(String)

        var errorDescription: String? {
            switch self {
            case .invalidHost: "Enter a valid SSH host or alias from your SSH configuration."
            case .unsupportedPath: "Enter an absolute Linux folder path."
            case .helperMissing: "The DiskScope SSH scanning helper is missing."
            case .invalidResponse: "The SSH host sent an incomplete or unsupported response."
            case .volumeChanged: "The remote volume changed during the scan. Refresh Volumes before scanning again."
            case .connection(let message): message
            }
        }
    }

    private struct Request: Encodable {
        let operation: String
        var path: String? = nil
        var identity: String? = nil
        var fileLimit: Int? = nil
    }

    private struct RemoteVolume: Decodable {
        let path: String
        let identity: String
        let capacity: Int64?
        let available: Int64?
        let usedFraction: Double?
    }

    private struct Message: Decodable {
        let kind: String
        var message: String?
        var volumes: [RemoteVolume]?
        var progress: ScanProgress?
        var path: String?
        var parent: String?
        var capacity: Int64?
        var bytes: Int64?
        var fileCount: Int?
        var directFileCount: Int?
        var files: [RemoteFile]?
    }

    private struct RemoteFile: Decodable {
        let bytes: Int64
        let name: String

        init(from decoder: any Decoder) throws {
            var values = try decoder.unkeyedContainer()
            bytes = try values.decode(Int64.self)
            name = try values.decode(String.self)
        }
    }

    static func validHost(_ host: String) -> Bool {
        host.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,252}\z"#, options: .regularExpression) != nil
    }

    static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0)
    }

    static func discover(_ host: String) throws -> [MountedVolume] {
        var found: [RemoteVolume]?
        try run(host, Request(operation: "volumes")) { message in
            if message.kind == "volumes" {
                found = message.volumes
            }
        }
        guard let found else {
            throw Failure.invalidResponse
        }
        return try found.map { volume in
            let root = try directoryURL(volume.path)
            let id = VolumeID(mountPath: root.path, fileSystem: volume.identity, source: root.path,
                              uuid: nil, identifier: nil, sshHost: host)
            return MountedVolume(
                id: id, name: root.path, capacity: volume.capacity, available: volume.available,
                target: ScanTarget(root: root, title: root.path, capacity: volume.capacity, volumeID: id, sshHost: host),
                isStartup: false, reportedUsedFraction: volume.usedFraction
            )
        }
    }

    static func folderTarget(_ path: String, host: String) throws -> ScanTarget {
        let url = try directoryURL(path)
        return ScanTarget(root: url, title: url.path, capacity: nil, sshHost: host)
    }

    func scan(_ target: ScanTarget, progress onProgress: @Sendable (ScanProgress) -> Void) throws -> ScanResult {
        guard let host = target.sshHost else {
            throw Failure.invalidHost
        }
        var root: URL?
        var capacity: Int64?
        var folders: [URL: FolderSummary] = [:]
        var children: [URL: [URL]] = [:]
        var progress = ScanProgress()
        var finished = false
        let request = Request(operation: "scan", path: target.root.path,
                              identity: target.volumeID?.fileSystem, fileLimit: FileScanner.fileLimit)

        try Self.run(host, request) { message in
            switch message.kind {
            case "root":
                root = try message.path.map(Self.directoryURL)
                capacity = message.capacity
            case "progress":
                if let update = message.progress {
                    progress = update
                    onProgress(update)
                }
            case "folder":
                guard let path = message.path, let bytes = message.bytes, let fileCount = message.fileCount,
                      let directCount = message.directFileCount, let files = message.files else {
                    throw Failure.invalidResponse
                }
                let url = try Self.directoryURL(path)
                if let parent = message.parent {
                    children[try Self.directoryURL(parent), default: []].append(url)
                }
                let rows = files.map {
                    ScanRow(url: url.appendingPathComponent($0.name, isDirectory: false),
                            name: $0.name, isFolder: false, bytes: $0.bytes)
                }
                folders[url] = FolderSummary(bytes: bytes, fileCount: fileCount,
                                             folders: children.removeValue(forKey: url) ?? [],
                                             largestFiles: rows, directFileCount: directCount)
            case "done":
                finished = true
            default:
                throw Failure.invalidResponse
            }
        }

        guard finished, let root, folders[root] != nil, children.isEmpty else {
            throw Failure.invalidResponse
        }
        let completedTarget = ScanTarget(root: root, title: root.path, capacity: capacity,
                                         volumeID: target.volumeID, sshHost: host)
        return ScanResult(target: completedTarget, folders: folders, progress: progress, completed: Date())
    }

    private static func directoryURL(_ path: String) throws -> URL {
        guard validPath(path) else {
            throw Failure.unsupportedPath
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func run(_ host: String, _ request: Request, receive: (Message) throws -> Void) throws {
        guard validHost(host) else {
            throw Failure.invalidHost
        }
        guard let helper = Bundle.main.url(forResource: "remote_scan", withExtension: "py") else {
            throw Failure.helperMissing
        }
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: helper)
        let output = Pipe()
        let errors = Pipe()
        let process = Process()
        let arguments = try JSONEncoder().encode(request).base64EncodedString()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-T", "-a", "-x", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=8", "-o", "ConnectionAttempts=1", "-o", "ClearAllForwardings=yes",
            "-o", "ControlPath=none", "-o", "PermitLocalCommand=no",
            "-o", "ServerAliveInterval=8", "-o", "ServerAliveCountMax=2",
            host, "python3 -IBu - '\(arguments)'"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
        }

        var descriptors = [output, errors].map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var stdout = Data()
        var stderr = Data()
        let decoder = JSONDecoder()
        while descriptors.contains(where: { $0.fd >= 0 }) || process.isRunning {
            try Task.checkCancellation()
            let active = poll(&descriptors, nfds_t(descriptors.count), 125)
            guard active >= 0 || errno == EINTR else {
                throw Failure.invalidResponse
            }
            for index in descriptors.indices where active > 0 && descriptors[index].revents != 0 {
                let count = read(descriptors[index].fd, &buffer, buffer.count)
                if count == 0 {
                    descriptors[index].fd = -1
                } else if count < 0 {
                    if errno != EINTR {
                        throw Failure.invalidResponse
                    }
                } else if index == 1 {
                    stderr.append(contentsOf: buffer.prefix(min(count, 8_192 - stderr.count)))
                } else {
                    stdout.append(contentsOf: buffer.prefix(count))
                    while let newline = stdout.firstIndex(of: 10) {
                        let line = stdout[..<newline]
                        let message: Message
                        do {
                            message = try decoder.decode(Message.self, from: line)
                        } catch {
                            throw Failure.invalidResponse
                        }
                        if message.kind == "error" {
                            throw Failure.connection(message.message ?? "The SSH host could not scan this folder.")
                        }
                        if message.kind == "changed" {
                            throw Failure.volumeChanged
                        }
                        try receive(message)
                        stdout.removeSubrange(...newline)
                    }
                    if stdout.count > 2_000_000 {
                        throw Failure.invalidResponse
                    }
                }
            }
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationStatus != 0 {
            let detail = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.connection(detail.isEmpty ? "SSH failed for \(host)." : "SSH failed for \(host). \(detail)")
        }
        guard stdout.isEmpty else {
            throw Failure.invalidResponse
        }
    }
}
