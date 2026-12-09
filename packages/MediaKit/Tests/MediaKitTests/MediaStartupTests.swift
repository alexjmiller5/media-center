import Foundation
import Testing
import Observation
@testable import MediaKit

@Suite @MainActor struct MediaStartupTests {
  @Test(arguments: [
    ("", "media-center-streaming"),
    (" \t\n ", "media-center-streaming"),
    ("  example-library-reader  ", "example-library-reader"),
  ])
  func connectRequestsTheDefaultOrExplicitSomaProfile(input: String, expected: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.profile = expected
    let session = try EnrollmentSession(store: store, factory: { _, token in fixture.token = token; return fixture })
    let model = MediaCenterModel(enrollment: session, storageRoot: root)
    model.endpoint = "https://example.test"
    model.enrollmentProfile = input
    let approval = try #require(model.begin())
    let params = try #require(URLComponents(url: approval, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(params.filter { $0.name == "profile" }.map(\.value) == [expected])
    #expect(store.records.values.first?.profile == expected)
    await session.poll()
    #expect(session.state == .connected)
    #expect(session.connection?.identity.profile == expected)
    let stored = try #require(store.records.values.first)
    let relaunched = try EnrollmentSession(store: store, factory: { _, _ in fixture })
    try await relaunched.restore(stored)
    #expect(relaunched.connection?.identity == session.connection?.identity)
  }

  private func waitForValidation(_ fixture: SyntheticStartupFixture) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !fixture.waiting && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(fixture.waiting)
  }
  private func seed(_ root: URL) async throws -> (MemoryCredentialStore, EnrollmentFixture, StoredCredential, MediaConnection) {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    let session = try EnrollmentSession(store: store, factory: { _, token in fixture.token = token; return fixture })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Test device")
    await session.poll()
    let credential = try #require(store.records.values.first)
    let connection = try #require(session.connection)
    try await ConnectionSnapshotStore(directory: root.appendingPathComponent("Connections")).save(connection)
    try await MediaCache(directory: root.appendingPathComponent("Cache")).store(
      .init(items: [], nextCursor: nil, rows: [["id": .string("cached-article"), "title": .string("Cached reading"), "status": .string("Unseen"), "saved": .bool(true), "updated_at": .string("2026-01-01T00:00:00.000Z"), "hub_at": .null, "deleted_at": .null]]),
      key: "feed:article:2:0:first", connection: connection.identity)
    try await DraftStore(directory: root.appendingPathComponent("Drafts")).save(.init(input: "Unsent capture", intent: .save), connection: connection.identity)
    return (store, fixture, credential, connection)
  }

  @Test func cursorQuietRoundSkipsQueriesAndChangedCountRefreshesBoundedWindow() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, fixture, _, connection) = try await seed(root)
    let first: CoreRow = ["id": .string("one"), "title": .string("One"), "status": .string("Unseen"), "saved": .bool(true), "updated_at": .string("2026-01-01T00:00:00.000Z"), "hub_at": .null, "deleted_at": .null]
    fixture.rows = [first]
    fixture.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 1)]
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: connection.identity, service: fixture)
    let library = MediaLibrary(connection: connection, workspace: workspace)
    await library.refresh()
    #expect(library.visible.map(\.title) == ["One"])
    await library.refresh()
    #expect(fixture.markRequests == 2)
    #expect(fixture.queries.count == 1)
    // A newest-mark tie is a change even when the timestamp is unchanged.
    fixture.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 2)]
    var second = first; second["id"] = .string("two"); second["title"] = .string("Two")
    fixture.rows = [second] // server window refills after the old item leaves it
    await library.refresh()
    #expect(library.visible.map(\.title) == ["Two"])
    #expect(fixture.queries.count == 2)
    #expect(fixture.queries.allSatisfy { $0.limit == 50 })
    library.preferences.sort = .oldest
    await library.refresh()
    #expect(fixture.queries.count == 3)
  }

  @Test func relaunchReadsOnlyNewArrivalsForTheSameFeed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, fixture, _, connection) = try await seed(root)
    let firstMark = "2026-01-01T00:00:00.000Z"
    let secondMark = "2026-01-01T00:00:01.000Z"
    func row(_ id: String, _ mark: String, status: String = "Unseen", deleted: CoreJSONValue = .null) -> CoreRow {
      ["id": .string(id), "title": .string(id), "status": .string(status), "saved": .number(1),
       "updated_at": .string(mark), "hub_at": .string(mark), "deleted_at": deleted]
    }
    let old = row("one", firstMark)
    let new = row("two", secondMark)
    fixture.rows = [old]
    fixture.marks = ["items": .init(value: firstMark, count: 1)]
    func workspace() -> MediaWorkspace {
      MediaWorkspace(drafts: DraftStore(directory: root),
        cache: MediaCache(directory: root.appendingPathComponent("Cache")))
    }
    let first = workspace()
    try await first.connect(identity: connection.identity, service: fixture)
    await MediaLibrary(connection: connection, workspace: first).refresh()
    #expect(fixture.queries.count == 1)

    let fresh = workspace()
    fresh.browseOffline(identity: connection.identity)
    let library = MediaLibrary(connection: connection, workspace: fresh)
    await library.refresh()
    #expect(library.visible.map(\.title) == ["one"])
    try await fresh.connect(identity: connection.identity, service: fixture)
    await library.refresh()
    #expect(fixture.queries.count == 1)
    #expect(fixture.arrivalRequests.isEmpty)

    fixture.marks = ["items": .init(value: secondMark, count: 1)]
    fixture.rows = [old, new]
    fixture.arrivalPage = .init(rows: [old, new], nextCursor: nil)
    await library.refresh()
    #expect(library.visible.map(\.title) == ["one", "two"])
    #expect(fixture.queries.count == 1)
    #expect(fixture.arrivalRequests.map(\.since) == [firstMark])
    #expect(fixture.arrivalRequests.first?.columns == fixture.queries.first?.columns)

    // A same-mark arrival can remove a matching row or change its query membership.
    let gone = row("one", secondMark, deleted: .string(secondMark))
    let finished = row("two", secondMark, status: "Done")
    fixture.marks = ["items": .init(value: secondMark, count: 2)]
    fixture.rows = []
    fixture.arrivalPage = .init(rows: [gone, finished], nextCursor: nil)
    await library.refresh()
    #expect(library.visible.isEmpty)
    #expect(fixture.queries.count == 1)
    #expect(fixture.arrivalRequests.map(\.since) == [firstMark, secondMark])
  }

  @Test func persistedFeedFallsBackForUnsafeDeltasAndClearsRevokedCache() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, fixture, _, connection) = try await seed(root)
    let cache = MediaCache(directory: root.appendingPathComponent("Cache"))
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root), cache: cache)
    try await workspace.connect(identity: connection.identity, service: fixture)
    let library = MediaLibrary(connection: connection, workspace: workspace)
    func tick(_ second: Int) async {
      fixture.marks = ["items": .init(value: "2026-01-01T00:00:0\(second).000Z", count: 1)]
      await library.refresh()
    }

    await tick(1)
    #expect(fixture.queries.count == 1)

    fixture.arrivalPage = .init(rows: [], nextCursor: "more")
    await tick(2)
    #expect(fixture.arrivalRequests.count == 1)
    #expect(fixture.queries.count == 2)

    fixture.arrivalPage = .init(rows: [], nextCursor: nil) // missing the new mark
    await tick(3)
    #expect(fixture.arrivalRequests.count == 2)
    #expect(fixture.queries.count == 3)

    library.preferences.sort = .oldest
    await tick(4)
    #expect(fixture.arrivalRequests.count == 2)
    #expect(fixture.queries.count == 4)

    fixture.arrivalError = .revoked
    await tick(5)
    #expect(workspace.connection == nil)
    #expect(fixture.queries.count == 4)
    #expect(await cache.page(key: "feed:article:0:0:first", connection: connection.identity) == nil)
  }

  @Test func fixtureDelayedRefreshRetainsRowsAndPersistsMonotonicReceipt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try SyntheticStartupFixture(directory: root)
    let model = MediaCenterModel(enrollment: fixture.enrollment, storageRoot: root)
    model.startupFixture = fixture
    let started = ProcessInfo.processInfo.systemUptime
    let launch = Task { await model.start() }
    try await waitForValidation(fixture)
    try fixture.accept(); await launch.value
    let library = try #require(model.library)
    let before = library.visible.map(\.identity)
    let refresh = Task { await fixture.refresh(library) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !fixture.waitingForRefresh && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(fixture.waitingForRefresh)
    #expect(library.visible.map(\.identity) == before)
    #expect(library.loading)
    fixture.releaseRefresh(); await refresh.value
    #expect(Set(library.visible.map(\.title)) == ["Cached reading", "New reading", "Refreshed reading"])
    let receipt = try JSONDecoder().decode([SyntheticStartupFixture.Event].self, from: Data(contentsOf: fixture.receiptURL))
    let names = receipt.map(\.name)
    #expect(names.contains("cache-ready"))
    #expect(names.suffix(4) == ["refresh-requested", "refresh-held", "refresh-released", "refresh-completed"])
    #expect(receipt.first(where: { $0.name == "refresh-held" })?.visible == 2)
    #expect(receipt.last?.visible == 3)
    #expect(zip(receipt, receipt.dropFirst()).allSatisfy { $0.uptime <= $1.uptime })
    #expect((receipt.first?.uptime ?? 0) >= started)
    #expect((receipt.last?.uptime ?? 0) > (receipt.first?.uptime ?? 0))
    let cachedIndex = try #require(names.firstIndex(of: "cache-ready"))
    let acceptedIndex = try #require(names.firstIndex(of: "validation-accepted"))
    #expect(cachedIndex < acceptedIndex)
    let raw = try String(contentsOf: fixture.receiptURL, encoding: .utf8)
    let token = try #require(fixture.enrollment.storedConnections().first?.token)
    #expect(!raw.contains(token))
    #expect((try FileManager.default.attributesOfItem(atPath: fixture.receiptURL.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let queryCount = fixture.queries.count
    await library.refresh()
    #expect(fixture.queries.count == queryCount) // real quiet cursor path, no row request
    #expect(!fixture.canHoldRefresh)
    #expect(fixture.receiptError == nil)
  }

  @Test func developmentFixtureExercisesRealStartupWithOneArrivalPull() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try SyntheticStartupFixture(directory: root)
    let model = MediaCenterModel(enrollment: fixture.enrollment, storageRoot: root)
    model.startupFixture = fixture
    let launch = Task { await model.start() }
    try await waitForValidation(fixture)
    #expect(model.library?.cards.map(\.title) == ["Cached reading"])
    #expect(!model.workspace.isOnline)
    #expect(model.workspace.drafts.isEmpty)
    #expect(fixture.queries.isEmpty)
    try fixture.accept()
    await launch.value
    #expect(Set(model.library?.cards.map(\.title) ?? []) == ["Cached reading", "New reading"])
    #expect(model.workspace.isOnline)
    #expect(fixture.queries.isEmpty)
    #expect(fixture.arrivalCount == 1)
  }

  @Test func syntheticStartupRequiresAnIsolatedUUIDWithoutOpeningSecureStorage() {
    let model = MediaCenterModel(arguments: ["test", "--synthetic-startup"])
    #expect(model.enrollment == nil)
    #expect(model.startupFixture == nil)
    #expect(model.error == "Synthetic startup requires an isolated test UUID.")
  }

  @Test func developmentFixtureDenialPurgesCacheAndPreservesDraft() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try SyntheticStartupFixture(directory: root)
    let model = MediaCenterModel(enrollment: fixture.enrollment, storageRoot: root)
    model.startupFixture = fixture
    let launch = Task { await model.start() }
    try await waitForValidation(fixture)
    let identity = try #require(model.library?.connection.identity)
    fixture.deny()
    await launch.value
    #expect(model.library == nil)
    #expect(model.workspace.connection == nil)
    #expect(await MediaCache(directory: root.appendingPathComponent("Cache")).page(key: "feed:article:2:0:first", connection: identity) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Connections").path).isEmpty)
    #expect(try await DraftStore(directory: root.appendingPathComponent("Drafts")).load(connection: identity).count == 1)
  }

  @Test func cachedLaunchShowsReadOnlyContentBeforeSessionReplies() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, fixture, _, connection) = try await seed(root)
    fixture.delay = true
    let session = try EnrollmentSession(store: store, factory: { _, _ in fixture })
    let model = MediaCenterModel(enrollment: session, storageRoot: root)
    let launch = Task { await model.start() }
    while fixture.pendingReply == nil { await Task.yield() }
    #expect(model.workspace.connection == connection.identity)
    #expect(model.library?.cards.map(\.title) == ["Cached reading"])
    #expect(model.workspace.isBrowsingSnapshot)
    #expect(!model.workspace.isOnline)
    #expect(model.workspace.drafts.isEmpty)
    #expect(model.offlineVideos == nil)
    let cachedLibrary = model.library
    fixture.delayQuery = true
    let reply = try fixture.sessionReply()
    await confirmation("Promotion never removes the visible connection", expectedCount: 0) { changed in
      withObservationTracking { _ = model.workspace.connection } onChange: { changed() }
      fixture.pendingReply?.resume(returning: reply); fixture.pendingReply = nil
      while fixture.pendingQuery == nil { await Task.yield() }
      #expect(model.library === cachedLibrary)
      #expect(model.library?.cards.map(\.title) == ["Cached reading"])
      #expect(model.workspace.isOnline)
      #expect(model.workspace.drafts.count == 1)
      fixture.pendingQuery?.resume(returning: .init(rows: [], nextCursor: nil)); fixture.pendingQuery = nil
      await launch.value
    }
    #expect(model.library?.visible.isEmpty == true) // successful empty reply replaces cached content
  }

  @Test func unavailableLaunchKeepsCacheReadOnlyAndCancelledLaunchCanRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, fixture, credential, _) = try await seed(root)
    fixture.replyError = HubError.unavailable
    let model = MediaCenterModel(enrollment: try EnrollmentSession(store: store, factory: { _, _ in fixture }), storageRoot: root)
    await model.start()
    #expect(model.library?.cards.map(\.title) == ["Cached reading"])
    #expect(model.workspace.isBrowsingSnapshot)
    #expect(model.workspace.drafts.isEmpty)
    fixture.replyError = nil; fixture.delay = true
    let launch = Task { await model.start() }
    while fixture.pendingReply == nil { await Task.yield() }
    launch.cancel()
    fixture.pendingReply?.resume(throwing: CancellationError()); fixture.pendingReply = nil
    await launch.value
    #expect(store.records[credential.id]?.state == .active)
    #expect(model.workspace.isBrowsingSnapshot)
    fixture.delay = false
    await model.start()
    #expect(model.workspace.isOnline)
  }

  @Test func disconnectDuringRestoreRejectsLateSessionReply() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, fixture, _, _) = try await seed(root)
    fixture.delay = true
    let model = MediaCenterModel(enrollment: try EnrollmentSession(store: store, factory: { _, _ in fixture }), storageRoot: root)
    let launch = Task { await model.start() }
    while fixture.pendingReply == nil { await Task.yield() }
    await model.disconnect()
    fixture.pendingReply?.resume(returning: try fixture.sessionReply()); fixture.pendingReply = nil
    await launch.value
    #expect(model.library == nil)
    #expect(model.workspace.connection == nil)
    #expect(!model.workspace.isOnline)
  }

  @Test func launchStillRetriesRevocationsWithoutAnActiveConnection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MemoryCredentialStore()
    try store.save(.init(endpoint: URL(string: "https://example.test")!, profile: "media-center", token: "revocation-test-token", state: .revoking))
    let fixture = EnrollmentFixture()
    let model = MediaCenterModel(enrollment: try EnrollmentSession(store: store, factory: { _, _ in fixture }), storageRoot: root)
    await model.start()
    #expect(fixture.revokes == 1)
    #expect(store.records.isEmpty)
    #expect(model.library == nil)
  }

  @Test func anotherCredentialCannotHydratePriorContent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, fixture, credential, _) = try await seed(root)
    store.records = [:]
    try store.save(.init(endpoint: credential.endpoint, profile: credential.profile, token: "another-test-token", state: .active, session: credential.session))
    fixture.delay = true
    let model = MediaCenterModel(enrollment: try EnrollmentSession(store: store, factory: { _, _ in fixture }), storageRoot: root)
    let launch = Task { await model.start() }
    while fixture.pendingReply == nil { await Task.yield() }
    #expect(model.hasStarted)
    #expect(model.starting)
    #expect(model.library == nil)
    #expect(model.workspace.connection == nil)
    fixture.pendingReply?.resume(throwing: HubError.unavailable); fixture.pendingReply = nil
    await launch.value
    #expect(!model.starting)
  }

  @Test(arguments: [HubError.revoked, .profileChanged]) func refusedLaunchPurgesContentButKeepsDrafts(_ reason: HubError) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, fixture, credential, connection) = try await seed(root)
    fixture.replyError = reason
    let model = MediaCenterModel(enrollment: try EnrollmentSession(store: store, factory: { _, _ in fixture }), storageRoot: root)
    await model.start()
    #expect(model.library == nil)
    #expect(model.workspace.connection == nil)
    #expect(await ConnectionSnapshotStore(directory: root.appendingPathComponent("Connections")).load(credential: credential) == nil)
    #expect(await MediaCache(directory: root.appendingPathComponent("Cache")).page(key: "feed:article:2:0:first", connection: connection.identity) == nil)
    #expect(try await DraftStore(directory: root.appendingPathComponent("Drafts")).load(connection: connection.identity).count == 1)
  }
}
