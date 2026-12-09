import Darwin
import Foundation

/// 録画（R16）の保存先。画像の `Captures` とは分け、D20の保存形式の契約に触れない。
/// 作業ファイルは隠しファイルとして作り、確定したら排他的な改名で公開する。
/// 画面の内容、パス、OSのエラー文はログや表示へ渡さない。
struct RecordingArchive: Sendable {
    enum ArchiveError: Error, Equatable, Sendable { case unavailable, noSpace, notPermitted, invalidSource }

    static let workingPrefix = ".oneclip-rec-"
    static let workingSuffix = ".tmp"
    static let publishedPrefix = "OneClip-Recording-"
    /// 編集画面の「保存してコピー」で書き出した動画（R17）。元の録画とは別の名前で残す。
    static let clipPrefix = "OneClip-Clip-"

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("OneClip", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    let directory: URL
    private let capacity: @Sendable (URL) -> Int64?

    /// `availableCapacity` はテストで空き容量を差し替えるためだけに使う。
    init(directory: URL = RecordingArchive.defaultDirectory,
         availableCapacity: (@Sendable (URL) -> Int64?)? = nil) {
        self.directory = directory.standardizedFileURL
        self.capacity = availableCapacity ?? RecordingArchive.systemAvailableCapacity
    }

    private static func classify(_ code: Int32) -> ArchiveError {
        switch code {
        case ENOSPC, EDQUOT, EFBIG: return .noSpace
        case EACCES, EPERM, EROFS: return .notPermitted
        default: return .unavailable
        }
    }

    /// 保存先の空き容量（バイト）。取得できない場合は nil。
    @Sendable static func systemAvailableCapacity(_ url: URL) -> Int64? {
        var target = url
        // 未作成の保存先は、存在する親で調べる。
        while !FileManager.default.fileExists(atPath: target.path), target.pathComponents.count > 1 {
            target.deleteLastPathComponent()
        }
        let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = values?.volumeAvailableCapacity { return Int64(plain) }
        return nil
    }

    func availableBytes() -> Int64? { capacity(directory) }

    /// 保存先を所有者だけが読める実ディレクトリとして用意する。リンク経由の保存先は拒否する。
    func prepareDirectory() throws {
        let parent = directory.deletingLastPathComponent()
        for url in [parent, directory] {
            if Darwin.mkdir(url.path, 0o700) != 0 && errno != EEXIST {
                if errno == ENOENT {
                    // Application Support がまだない新しいコンテナだけ、親を作ってからやり直す。
                    let grand = parent.deletingLastPathComponent()
                    guard Darwin.mkdir(grand.path, 0o700) == 0 || errno == EEXIST,
                          Darwin.mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw Self.classify(errno) }
                } else {
                    throw Self.classify(errno)
                }
            }
            var info = stat()
            guard Darwin.lstat(url.path, &info) == 0 else { throw Self.classify(errno) }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_uid == geteuid() else {
                throw ArchiveError.invalidSource
            }
            if url == directory, info.st_mode & 0o7777 != 0o700 {
                guard Darwin.chmod(url.path, 0o700) == 0 else { throw ArchiveError.invalidSource }
            }
        }
    }

    /// AVAssetWriter が新しく作る作業ファイルの場所。ファイル自体はまだ作らない。
    func makeWorkingFileURL() throws -> URL {
        try prepareDirectory()
        let url = directory.appendingPathComponent(Self.workingPrefix + UUID().uuidString + Self.workingSuffix,
                                                   isDirectory: false)
        var info = stat()
        guard Darwin.lstat(url.path, &info) != 0, errno == ENOENT else { throw ArchiveError.invalidSource }
        return url
    }

    /// 書き終えた作業ファイルを、上書きせずに公開名へ改名する。
    func publish(workingFile: URL, prefix: String = RecordingArchive.publishedPrefix) throws -> URL {
        guard isInDirectory(workingFile),
              isWorkingName(workingFile.lastPathComponent) else { throw ArchiveError.invalidSource }
        try prepareDirectory()
        var info = stat()
        guard Darwin.lstat(workingFile.path, &info) == 0 else { throw Self.classify(errno) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size > 0 else { throw ArchiveError.invalidSource }
        guard Darwin.chmod(workingFile.path, 0o600) == 0 else { throw Self.classify(errno) }
        guard prefix == Self.publishedPrefix || prefix == Self.clipPrefix else { throw ArchiveError.invalidSource }
        let name = prefix + Self.timestamp() + "-" + UUID().uuidString + ".mp4"
        let destination = directory.appendingPathComponent(name, isDirectory: false)
        guard Darwin.renamex_np(workingFile.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.classify(errno)
        }
        return destination
    }

    /// 確定できなかった作業ファイルを消す。AVAssetWriter が作業ファイル名に続けて作る補助ファイルも消す。
    /// 保存先の外や公開済みのファイルには触れない。
    @discardableResult
    func discard(workingFile: URL) -> Bool {
        let base = workingFile.lastPathComponent
        guard isInDirectory(workingFile),
              isWorkingName(base) else { return false }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = false
        for name in names where name == base || name.hasPrefix(base + ".") {
            let path = directory.appendingPathComponent(name, isDirectory: false).path
            var info = stat()
            guard Darwin.lstat(path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid() else { continue }
            if Darwin.unlink(path) == 0 && name == base { removed = true }
        }
        return removed
    }

    /// 異常終了で残った作業ファイルのうち、このプロセスの起動前に作られたものだけを削除する。
    @discardableResult
    func removeStaleWorkingFiles(createdBefore launch: Date) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        let cutoff = Int(launch.timeIntervalSince1970)
        var removed = 0
        for name in names where isWorkingOrSidecarName(name) {
            let path = directory.appendingPathComponent(name, isDirectory: false).path
            var info = stat()
            guard Darwin.lstat(path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == geteuid(), info.st_nlink == 1,
                  Int(info.st_mtimespec.tv_sec) < cutoff else { continue }
            if Darwin.unlink(path) == 0 { removed += 1 }
        }
        return removed
    }

    /// 末尾の「/」の有無に左右されないよう、パスで比べる。
    private func isInDirectory(_ file: URL) -> Bool {
        file.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    private func isWorkingName(_ name: String) -> Bool {
        name.hasPrefix(Self.workingPrefix) && name.hasSuffix(Self.workingSuffix) && !name.contains("/")
    }

    /// 作業ファイルと、それに続く名前の補助ファイル（起動時の掃除の対象）。
    private func isWorkingOrSidecarName(_ name: String) -> Bool {
        name.hasPrefix(Self.workingPrefix) && name.contains(Self.workingSuffix) && !name.contains("/")
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: Date())
    }
}
