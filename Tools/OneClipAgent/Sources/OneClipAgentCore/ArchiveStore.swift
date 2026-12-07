import Foundation

/// Read/write access to OneClip's saved-capture archive, following the same
/// on-disk contract the app uses (`CaptureArchive`):
/// - Location: `<root>/Application Support/OneClip/Captures/`
/// - Originals: `OneClip-<yyyy-MM-dd-HHmmss>-<UUID>.png`
/// - Edited copies: `<original base>-edited-<UUID>.png`
/// - The trailing UUID is the stable item ID. It is never reused.
/// The CLI never prints image bytes; items are metadata only.
public struct ArchiveItem: Sendable, Equatable {
    public let id: String
    public let kind: String // "original" | "edited"
    public let fileName: String
    public let bytes: Int
    public let filenameTimestamp: String
    public let createdAt: Date?
    public let modifiedAt: Date?

    public func jsonObject() -> AgentJSONValue {
        var pairs: [(String, AgentJSONValue)] = [
            ("id", .string(id)),
            ("kind", .string(kind)),
            ("file_name", .string(fileName)),
            ("bytes", .int(bytes)),
            ("filename_timestamp", .string(filenameTimestamp)),
        ]
        if let createdAt {
            pairs.append(("created_at", .string(AgentISO8601.string(from: createdAt))))
        }
        if let modifiedAt {
            pairs.append(("modified_at", .string(AgentISO8601.string(from: modifiedAt))))
        }
        return .object(pairs)
    }
}

public enum AgentISO8601 {
    public static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

public struct TrashedItem: Sendable, Equatable {
    public let id: String
    public let fileName: String
    public let bytes: Int
}

public struct ArchiveScan: Sendable {
    public let items: [ArchiveItem]
    public let nonconformingNames: [String]
    public let symlinkNames: [String]
}

public struct ArchiveStore: Sendable {
    public static let defaultBundleID = "local.OneClip"

    public let root: URL
    public let isDefaultRoot: Bool

    /// Real `~/Library` directories. The passwd home and `$HOME` can disagree
    /// (e.g. root shells with a user's HOME); the production guard protects both.
    public static var realLibraryDirectories: [URL] {
        var urls = [FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)]
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            urls.append(URL(fileURLWithPath: home).appendingPathComponent("Library", isDirectory: true))
        }
        return urls
    }

    /// The app is sandboxed, so its data lives in its container, not in `~/Library` itself.
    public static func containerRoot(bundleID: String) -> URL {
        realLibraryDirectories[0]
            .appendingPathComponent("Containers/\(bundleID)/Data/Library", isDirectory: true)
    }

    public init(root: URL?, bundleID: String = ArchiveStore.defaultBundleID) {
        if let root {
            self.root = root.standardizedFileURL
            self.isDefaultRoot = false
        } else {
            self.root = Self.containerRoot(bundleID: bundleID)
            self.isDefaultRoot = true
        }
    }

    /// True when the root, or a data directory reached through it, lies inside a real
    /// `~/Library`. Directories are compared by file identity, so symlinks, letter case
    /// and firmlinks cannot spell their way around the guard.
    public var touchesRealData: Bool {
        if isDefaultRoot { return true }
        let protected = Self.realLibraryDirectories.compactMap { Self.identity($0.path) }
        return [root, capturesDirectory, agentDirectory].contains { url in
            var existing = url.standardizedFileURL
            while existing.path != "/" && !FileManager.default.fileExists(atPath: existing.path) {
                existing.deleteLastPathComponent()
            }
            guard let resolved = realpath(existing.path, nil) else { return true }
            defer { free(resolved) }
            var current = URL(fileURLWithPath: String(cString: resolved))
            while true {
                if let value = Self.identity(current.path), protected.contains(value) { return true }
                if current.path == "/" { return false }
                current.deleteLastPathComponent()
            }
        }
    }

    private static func identity(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
    }

    public var capturesDirectory: URL {
        root.appendingPathComponent("Application Support/OneClip/Captures", isDirectory: true)
    }

    public var agentDirectory: URL {
        root.appendingPathComponent("Application Support/OneClip/Agent", isDirectory: true)
    }

    public var trashDirectory: URL {
        capturesDirectory.appendingPathComponent(".trash", isDirectory: true)
    }

    public func preferencesURL(bundleID: String) -> URL {
        root.appendingPathComponent("Preferences/\(bundleID).plist")
    }

    public var capturesDirectoryExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: capturesDirectory.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    // MARK: - Filename grammar (shared contract with the app)

    static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()

    /// Parses a capture file name into (id, kind, timestamp). Returns nil for
    /// names outside the archive grammar.
    public static func parse(fileName: String) -> (id: String, kind: String, timestamp: String)? {
        guard fileName.hasSuffix(".png") else { return nil }
        let stem = String(fileName.dropLast(4))
        // Trailing "-<UUID>" (36 chars) is the stable ID.
        guard stem.count > 37 else { return nil }
        let uuidStart = stem.index(stem.endIndex, offsetBy: -36)
        guard stem[stem.index(before: uuidStart)] == "-",
              let uuid = UUID(uuidString: String(stem[uuidStart...])) else { return nil }
        let head = String(stem[..<stem.index(before: uuidStart)])
        if head.hasSuffix("-edited") {
            let base = String(head.dropLast("-edited".count))
            guard let timestamp = parseOriginalStem(base) else { return nil }
            return (uuid.uuidString.lowercased(), "edited", timestamp)
        }
        guard let timestamp = parseOriginalHead(head) else { return nil }
        return (uuid.uuidString.lowercased(), "original", timestamp)
    }

    private static func parseOriginalHead(_ head: String) -> String? {
        // "OneClip-" (8) + "yyyy-MM-dd-HHmmss" (17)
        guard head.hasPrefix("OneClip-"), head.count == 25 else { return nil }
        let timestamp = String(head.dropFirst(8))
        guard timestampFormatter.date(from: timestamp) != nil else { return nil }
        return timestamp
    }

    /// The full stem of an original capture: `OneClip-<timestamp>-<UUID>` (62
    /// chars). Edited copies are named `<original stem>-edited-<UUID>`.
    private static func parseOriginalStem(_ stem: String) -> String? {
        guard stem.count == 62 else { return nil }
        let separator = stem.index(stem.startIndex, offsetBy: 25)
        guard stem[separator] == "-",
              UUID(uuidString: String(stem[stem.index(after: separator)...])) != nil else { return nil }
        return parseOriginalHead(String(stem.prefix(25)))
    }

    // MARK: - Reading

    public func scan(deadline: AgentDeadline) throws -> ArchiveScan {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: capturesDirectory.path)
        } catch CocoaError.fileReadNoSuchFile {
            // Only a missing directory means "no captures". A refused read must not look empty.
            return ArchiveScan(items: [], nonconformingNames: [], symlinkNames: [])
        } catch {
            throw AgentError.permission("Cannot read the captures directory: \(error.localizedDescription)")
        }
        var items: [ArchiveItem] = []
        var nonconforming: [String] = []
        var symlinks: [String] = []
        for name in names.sorted() {
            try deadline.check()
            if name == ".trash" { continue }
            let url = capturesDirectory.appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                            .fileSizeKey, .creationDateKey, .contentModificationDateKey])
            if values?.isSymbolicLink == true {
                symlinks.append(name)
                continue
            }
            guard values?.isRegularFile == true else { continue }
            guard let parsed = Self.parse(fileName: name) else {
                nonconforming.append(name)
                continue
            }
            items.append(ArchiveItem(
                id: parsed.id, kind: parsed.kind, fileName: name,
                bytes: values?.fileSize ?? 0, filenameTimestamp: parsed.timestamp,
                createdAt: values?.creationDate, modifiedAt: values?.contentModificationDate))
        }
        items.sort { ($0.filenameTimestamp, $0.id) < ($1.filenameTimestamp, $1.id) }
        return ArchiveScan(items: items, nonconformingNames: nonconforming, symlinkNames: symlinks)
    }

    public func item(id: String, deadline: AgentDeadline) throws -> ArchiveItem {
        let scan = try scan(deadline: deadline)
        guard let item = scan.items.first(where: { $0.id == id.lowercased() }) else {
            throw AgentError.notFound("No saved capture with id \(id).",
                                      details: ["id": .string(id)])
        }
        return item
    }

    public static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public func hasValidPNGSignature(_ item: ArchiveItem) -> Bool {
        let url = capturesDirectory.appendingPathComponent(item.fileName)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8), data.count == 8 else { return false }
        return [UInt8](data) == Self.pngSignature
    }

    // MARK: - Writing

    /// Copies an item to a destination directory. Refuses to overwrite.
    public func export(item: ArchiveItem, toDirectory destination: URL) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            throw AgentError.permission("Cannot create the destination directory: \(error.localizedDescription)")
        }
        let target = destination.appendingPathComponent(item.fileName)
        if FileManager.default.fileExists(atPath: target.path) {
            throw AgentError(code: .conflict,
                             message: "Destination already exists: \(target.path). Nothing was overwritten.",
                             exitCode: .appFailure)
        }
        do {
            try FileManager.default.copyItem(at: capturesDirectory.appendingPathComponent(item.fileName), to: target)
        } catch {
            throw AgentError.appFailure("Export failed: \(error.localizedDescription)", retryable: true)
        }
        return target
    }

    /// Moves an item into `Captures/.trash/` so deletion stays recoverable.
    public func quarantine(item: ArchiveItem) throws -> String {
        do {
            try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        } catch {
            throw AgentError.permission("Cannot create the trash directory: \(error.localizedDescription)")
        }
        var targetName = item.fileName
        var counter = 2
        while FileManager.default.fileExists(atPath: trashDirectory.appendingPathComponent(targetName).path) {
            targetName = String(item.fileName.dropLast(4)) + "-\(counter).png"
            counter += 1
        }
        do {
            try FileManager.default.moveItem(at: capturesDirectory.appendingPathComponent(item.fileName),
                                             to: trashDirectory.appendingPathComponent(targetName))
        } catch {
            throw AgentError.appFailure("Delete failed: \(error.localizedDescription)", retryable: true)
        }
        return ".trash/\(targetName)"
    }

    /// Regular files in `.trash` that `quarantine` could have put there. Links,
    /// directories and foreign names are counted as skipped and never touched.
    public func trashedItems(deadline: AgentDeadline) throws -> (items: [TrashedItem], skipped: Int) {
        var info = stat()
        guard lstat(trashDirectory.path, &info) == 0 else {
            if errno == ENOENT { return ([], 0) }
            throw AgentError.permission("Cannot read the trash directory: \(String(cString: strerror(errno)))")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AgentError.permission("The trash path is not a real directory. Nothing was removed.")
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: trashDirectory.path)
        } catch {
            throw AgentError.permission("Cannot read the trash directory: \(error.localizedDescription)")
        }
        var items: [TrashedItem] = []
        var skipped = 0
        for name in names.sorted() where name != ".DS_Store" {
            try deadline.check()
            var entry = stat()
            guard let id = Self.trashedID(fileName: name),
                  lstat(trashDirectory.appendingPathComponent(name).path, &entry) == 0,
                  (entry.st_mode & S_IFMT) == S_IFREG else {
                skipped += 1
                continue
            }
            items.append(TrashedItem(id: id, fileName: name, bytes: Int(entry.st_size)))
        }
        return (items, skipped)
    }

    /// The stable ID of a trashed file, allowing the `-<n>` suffix `quarantine` adds on collision.
    static func trashedID(fileName: String) -> String? {
        if let parsed = parse(fileName: fileName) { return parsed.id }
        guard let suffix = fileName.range(of: "-[0-9]+\\.png$", options: .regularExpression) else { return nil }
        return parse(fileName: fileName[..<suffix.lowerBound] + ".png")?.id
    }

    /// Permanently removes trashed files. `unlink` never recurses or follows a link.
    public func purge(_ items: [TrashedItem]) throws {
        var removed: [String] = []
        for item in items {
            guard unlink(trashDirectory.appendingPathComponent(item.fileName).path) == 0 else {
                throw AgentError(code: .appFailure,
                                 message: "Purge failed: \(String(cString: strerror(errno)))",
                                 exitCode: .appFailure, retryable: true,
                                 details: ["purged": .array(removed.map { .string($0) })])
            }
            removed.append(item.fileName)
        }
    }

    public func trashedCount() -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: trashDirectory.path) else { return 0 }
        return names.filter { $0 != ".DS_Store" }.count
    }
}
