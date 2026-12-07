import XCTest
@testable import OneClipAgentCore

final class OneClipAgentCoreTests: XCTestCase {
    private var tempRoot: URL!
    private var store: ArchiveStore!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("oneclip-agent-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = ArchiveStore(root: tempRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private var deadline: AgentDeadline { AgentDeadline(timeoutSeconds: 10) }

    func testParseOriginalName() {
        let parsed = ArchiveStore.parse(fileName: "OneClip-2026-01-01-100000-11111111-1111-4111-8111-111111111111.png")
        XCTAssertEqual(parsed?.id, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(parsed?.kind, "original")
        XCTAssertEqual(parsed?.timestamp, "2026-01-01-100000")
    }

    func testParseEditedName() {
        let parsed = ArchiveStore.parse(fileName: "OneClip-2026-01-01-100000-11111111-1111-4111-8111-111111111111-edited-44444444-4444-4444-8444-444444444444.png")
        XCTAssertEqual(parsed?.id, "44444444-4444-4444-8444-444444444444")
        XCTAssertEqual(parsed?.kind, "edited")
    }

    func testParseRejectsForeignNames() {
        XCTAssertNil(ArchiveStore.parse(fileName: "screenshot.png"))
        XCTAssertNil(ArchiveStore.parse(fileName: "OneClip-notadate-11111111-1111-4111-8111-111111111111.png"))
        XCTAssertNil(ArchiveStore.parse(fileName: "OneClip-2026-01-01-100000-not-a-uuid.png"))
        XCTAssertNil(ArchiveStore.parse(fileName: "OneClip-2026-01-01-100000-11111111-1111-4111-8111-111111111111.jpg"))
    }

    func testSeedScanExportDelete() throws {
        let seeded = try TestFixtures.seed(store: store)
        XCTAssertEqual(seeded.created.count, 4)

        let scan = try store.scan(deadline: deadline)
        XCTAssertEqual(scan.items.count, 4)
        XCTAssertEqual(scan.items.filter { $0.kind == "edited" }.count, 1)
        XCTAssertTrue(scan.nonconformingNames.isEmpty)

        let first = try store.item(id: "11111111-1111-4111-8111-111111111111", deadline: deadline)
        XCTAssertTrue(store.hasValidPNGSignature(first))

        let destination = tempRoot.appendingPathComponent("out", isDirectory: true)
        let exported = try store.export(item: first, toDirectory: destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        XCTAssertThrowsError(try store.export(item: first, toDirectory: destination)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .conflict)
        }

        let trashPath = try store.quarantine(item: first)
        XCTAssertTrue(trashPath.hasPrefix(".trash/"))
        let after = try store.scan(deadline: deadline)
        XCTAssertEqual(after.items.count, 3)
        XCTAssertEqual(store.trashedCount(), 1)
    }

    func testSeedRefusesDefaultRoot() {
        let defaultStore = ArchiveStore(root: nil)
        XCTAssertThrowsError(try TestFixtures.seed(store: defaultStore)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .productionGuard)
        }
    }

    func testSeedRefusesHomeEnvRoot() {
        // When $HOME and the passwd home disagree, both count as the real root.
        guard let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty else { return }
        let envRoot = URL(fileURLWithPath: home).appendingPathComponent("Library", isDirectory: true)
        let store = ArchiveStore(root: envRoot)
        XCTAssertTrue(store.touchesRealData)
        XCTAssertThrowsError(try TestFixtures.seed(store: store)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .productionGuard)
        }
    }

    func testDefaultRootIsTheAppContainer() {
        let store = ArchiveStore(root: nil, bundleID: "com.example.build")
        XCTAssertTrue(store.capturesDirectory.path.hasSuffix(
            "/Library/Containers/com.example.build/Data/Library/Application Support/OneClip/Captures"))
        XCTAssertTrue(store.isDefaultRoot)
    }

    func testGuardCoversContainersAndLinksIntoRealLibrary() throws {
        // Nothing is written here: only the guard is evaluated.
        let library = ArchiveStore.realLibraryDirectories[0]
        XCTAssertTrue(ArchiveStore(root: library.appendingPathComponent("Containers/none.example/Data/Library")).touchesRealData)
        let link = tempRoot.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: library)
        XCTAssertTrue(ArchiveStore(root: link).touchesRealData)
        XCTAssertTrue(ArchiveStore(root: link.appendingPathComponent("not-yet-created")).touchesRealData)
        XCTAssertFalse(store.touchesRealData)
    }

    func testSeedRefusesRootHoldingOtherData() throws {
        try FileManager.default.createDirectory(at: store.capturesDirectory, withIntermediateDirectories: true)
        let kept = store.capturesDirectory.appendingPathComponent("someone.png")
        try Data([1]).write(to: kept)
        XCTAssertThrowsError(try TestFixtures.seed(store: store)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .productionGuard)
        }
        XCTAssertThrowsError(try TestFixtures.reset(store: store))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testResetRequiresSeedMarker() throws {
        XCTAssertThrowsError(try TestFixtures.reset(store: store)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .productionGuard)
        }
        _ = try TestFixtures.seed(store: store)
        let removed = try TestFixtures.reset(store: store)
        XCTAssertGreaterThan(removed, 0)
        let scan = try store.scan(deadline: deadline)
        XCTAssertEqual(scan.items.count, 0)
    }

    func testHistoryRoundTripAndIdempotencyLookup() throws {
        let history = HistoryStore(store: store)
        // No `request`: the shape written by earlier builds.
        history.append(command: "export", requestID: "req-1", ok: true, errorCode: nil,
                       idempotencyKey: "key-1",
                       summary: .object([("id", .string("abc")), ("destination", .string("/tmp/x.png"))]))
        history.append(command: "delete", requestID: "req-2", ok: false, errorCode: "not_found",
                       idempotencyKey: nil, summary: nil)
        let result = history.entries(limit: 0)
        XCTAssertEqual(result.entries.count, 2)
        XCTAssertEqual(result.skippedLines, 0)
        func request(_ id: String, _ directory: String) -> AgentJSONValue {
            .object([("id", .string(id)),
                     ("destination_directory", .string(HistoryStore.canonicalPath(URL(fileURLWithPath: directory))))])
        }
        let hit = try history.replay(idempotencyKey: "key-1", command: "export", request: request("abc", "/tmp"))
        XCTAssertEqual(hit?.summary, .object([("destination", .string("/tmp/x.png")), ("id", .string("abc"))]))
        XCTAssertNil(try history.replay(idempotencyKey: "key-2", command: "export", request: request("abc", "/tmp")))
        for (command, other) in [("export", request("def", "/tmp")), ("export", request("abc", "/var")),
                                 ("delete", AgentJSONValue.object([("id", .string("abc"))]))] {
            XCTAssertThrowsError(try history.replay(idempotencyKey: "key-1", command: command, request: other)) { error in
                XCTAssertEqual((error as? AgentError)?.code, .conflict)
            }
        }
    }

    func testPurgeRemovesOnlyTrashedCaptures() throws {
        _ = try TestFixtures.seed(store: store)
        let first = try store.item(id: "11111111-1111-4111-8111-111111111111", deadline: deadline)
        _ = try store.quarantine(item: first)
        try TestFixtures.pngData.write(to: store.capturesDirectory.appendingPathComponent(first.fileName))
        _ = try store.quarantine(item: first) // collides, gets "-2"
        let outside = tempRoot.appendingPathComponent("keep.png")
        try Data([1]).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: store.trashDirectory.appendingPathComponent(TestFixtures.fileNames[1]), withDestinationURL: outside)
        try Data([1]).write(to: store.trashDirectory.appendingPathComponent("foreign.txt"))

        let trash = try store.trashedItems(deadline: deadline)
        XCTAssertEqual(trash.items.map(\.id), [first.id, first.id])
        XCTAssertEqual(trash.skipped, 2)
        try store.purge(trash.items)
        XCTAssertEqual(try store.trashedItems(deadline: deadline).items.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertEqual(try store.scan(deadline: deadline).items.count, 3)
    }

    func testPurgeRefusesSymlinkedTrash() throws {
        _ = try TestFixtures.seed(store: store)
        try FileManager.default.createSymbolicLink(at: store.trashDirectory,
                                                   withDestinationURL: store.capturesDirectory)
        XCTAssertThrowsError(try store.trashedItems(deadline: deadline)) { error in
            XCTAssertEqual((error as? AgentError)?.code, .permissionDenied)
        }
    }

    func testAppBundleInfoRequiresMatchingBundle() throws {
        let app = tempRoot.appendingPathComponent("OneClip.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "local.OneClip",
                                   "CFBundleShortVersionString": "9.8.7", "CFBundleVersion": "65"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertEqual(AppBundleInfo.find(bundleID: "local.OneClip", candidates: [app])?.version, "9.8.7")
        XCTAssertNil(AppBundleInfo.find(bundleID: "com.example.other", candidates: [app]))
        XCTAssertNil(AppBundleInfo.find(bundleID: "local.OneClip", candidates: [tempRoot]))
    }

    func testPreferencesRendering() throws {
        let preferencesDir = tempRoot.appendingPathComponent("Preferences", isDirectory: true)
        try FileManager.default.createDirectory(at: preferencesDir, withIntermediateDirectories: true)
        let domain: [String: Any] = [
            "OneClip.hasSeenWelcome": true,
            "OneClip.singleCaptureHotKey.v1": Data([0x01, 0x02, 0x03]),
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0)
        try data.write(to: preferencesDir.appendingPathComponent("local.OneClip.plist"))

        let reader = PreferencesReader(store: store)
        XCTAssertTrue(reader.domainExists(bundleID: "local.OneClip"))
        let loaded = try reader.loadDomain(bundleID: "local.OneClip")
        XCTAssertEqual(PreferencesReader.render(value: loaded["OneClip.hasSeenWelcome"]!), .bool(true))
        XCTAssertEqual(PreferencesReader.render(value: loaded["OneClip.singleCaptureHotKey.v1"]!),
                       .object([("present", .bool(true)), ("bytes", .int(3)), ("type", .string("data"))]))
        XCTAssertThrowsError(try reader.loadDomain(bundleID: "com.example.missing")) { error in
            XCTAssertEqual((error as? AgentError)?.exitCode, .notFound)
        }
    }

    func testPostDestinationsPreferenceIsKnownArray() {
        XCTAssertEqual(PreferencesReader.knownKeys.first { $0.key == "OneClip.postDestinations" }?.kind, "array")
    }

    func testEnvelopeShapes() {
        let success = AgentEnvelope.success(data: .object([("a", .int(1))]), requestID: "req")
        let successObject = try? JSONSerialization.jsonObject(with: success) as? [String: Any]
        XCTAssertEqual(successObject?["ok"] as? Bool, true)
        XCTAssertEqual((successObject?["meta"] as? [String: Any])?["schema_version"] as? Int, 1)

        let failure = AgentEnvelope.failure(error: .notFound("missing"), requestID: "req")
        let failureObject = try? JSONSerialization.jsonObject(with: failure) as? [String: Any]
        XCTAssertEqual(failureObject?["ok"] as? Bool, false)
        XCTAssertEqual((failureObject?["error"] as? [String: Any])?["code"] as? String, "not_found")
    }

    func testItemNotFound() {
        XCTAssertThrowsError(try store.item(id: "99999999-9999-4999-8999-999999999999", deadline: deadline)) { error in
            XCTAssertEqual((error as? AgentError)?.exitCode, .notFound)
        }
    }
}
