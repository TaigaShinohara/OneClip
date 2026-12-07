import Foundation

/// Version of an installed OneClip.app, read from its own Info.plist. This is the
/// copy on disk, which is not necessarily the process that is currently running.
public struct AppBundleInfo: Sendable, Equatable {
    public let path: String
    public let version: String
    public let build: String

    public static var standardLocations: [URL] {
        [URL(fileURLWithPath: "/Applications/OneClip.app"),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/OneClip.app")]
    }

    /// The first candidate that is the requested build and states both versions.
    public static func find(bundleID: String, candidates: [URL]) -> AppBundleInfo? {
        for app in candidates {
            guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  plist["CFBundleIdentifier"] as? String == bundleID,
                  let version = plist["CFBundleShortVersionString"] as? String,
                  let build = plist["CFBundleVersion"] as? String else { continue }
            return AppBundleInfo(path: app.path, version: version, build: build)
        }
        return nil
    }
}
