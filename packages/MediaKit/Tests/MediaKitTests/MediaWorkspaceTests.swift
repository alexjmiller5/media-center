import Foundation
import Testing

@testable import MediaKit

@MainActor final class DelayedService: MediaService {
  var queryCount = 0
  var marks: [String: TableMark]?
  func tableMarks(_ tables: [String]) async throws -> [String: TableMark]? { marks }
  var queryContinuation: CheckedContinuation<RowPage, any Error>?
  var captureContinuation: CheckedContinuation<CaptureReceipt, any Error>?
  var patchCount = 0
  var captureCount = 0
  var patchError: HubError?
  var queryError: HubError?
  var captureError: HubError?
  var receiptError: HubError?
  var delayPatch = false
  var patchContinuation: CheckedContinuation<PatchReceipt, any Error>?
  func query(_ request: RowQuery) async throws -> RowPage {
    queryCount += 1
    if let queryError { throw queryError }
    return try await withCheckedThrowingContinuation { queryContinuation = $0 }
  }
  func patch(_ edit: ConditionalEdit) async throws -> PatchReceipt {
    patchCount += 1
    if let patchError { throw patchError }
    if delayPatch { return try await withCheckedThrowingContinuation { patchContinuation = $0 } }
    return .init(id: edit.id, revision: .init(updatedAt: "2026-01-02T00:00:00.000Z", hubAt: nil))
  }
  func submitCapture(_ request: CaptureRequest) async throws -> CaptureReceipt {
    captureCount += 1
    if let captureError { throw captureError }
    return try await withCheckedThrowingContinuation { captureContinuation = $0 }
  }
  func captureReceipt(id: String) async throws -> CaptureReceipt {
    if let receiptError { throw receiptError }
    return .init(requestId: id, state: "uncertain")
  }
  func close() {}
}

@Suite @MainActor struct MediaWorkspaceTests {
  func fixture(_ host: String = "one.example") throws -> ConnectionIdentity {
    try .init(
      endpoint: URL(string: "https://\(host)")!, profile: "media", revision: "v1",
      credentialID: "synthetic-fingerprint")
  }
  func root() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  @Test(arguments: [false, true], [false, true])
  func olderReadCannotReplaceNewerRowsMemoOrCache(newRound: Bool, oldFails: Bool) async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root.appendingPathComponent("drafts")), cache: cache)
    let service = DelayedService()
    service.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 1)]
    let identity = try fixture()
    try await workspace.connect(identity: identity, service: service)
    let query = RowQuery(table: "items", columns: ["id"], limit: 1)
    await workspace.beginRefresh(tables: ["items"])
    let old = Task { await workspace.load(query, key: "feed", cacheKey: "feed") }
    while service.queryContinuation == nil { await Task.yield() }
    let oldReply = try #require(service.queryContinuation); service.queryContinuation = nil
    if newRound {
      service.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 2)]
      await workspace.beginRefresh(tables: ["items"])
    }
    let fresh = Task { await workspace.load(query, key: "feed", cacheKey: "feed") }
    while service.queryContinuation == nil { await Task.yield() }
    service.queryContinuation?.resume(returning: .init(rows: [["id": .string("new")]], nextCursor: nil))
    service.queryContinuation = nil
    await fresh.value
    if oldFails { oldReply.resume(throwing: HubError.unavailable) }
    else { oldReply.resume(returning: .init(rows: [["id": .string("old")]], nextCursor: nil)) }
    await old.value
    #expect(workspace.rows["feed"]?.rows.first?["id"] == .string("new"))
    #expect(workspace.isOnline)
    #expect(await cache.page(key: "feed", connection: identity)?.rows.first?["id"] == .string("new"))
    service.queryError = .forbidden // a missed quiet memo fails immediately instead of hanging
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "feed", cacheKey: "feed")
    #expect(service.queryCount == 2)
    #expect(workspace.rows["feed"]?.rows.first?["id"] == .string("new"))
  }

  @Test func mutationInvalidatesPendingReadBeforeItCanPublish() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root.appendingPathComponent("drafts")), cache: cache)
    let service = DelayedService()
    let identity = try fixture()
    try await workspace.connect(identity: identity, service: service)
    let read = Task { await workspace.load(.init(table: "items", columns: ["id"]), key: "feed", cacheKey: "feed") }
    while service.queryContinuation == nil { await Task.yield() }
    let draft = MediaDraft(edit: .init(table: "items", id: "one", values: ["saved": .bool(true)], expectedRevision: .init(updatedAt: "2026-01-01T00:00:00.000Z", hubAt: nil)))
    try await workspace.keep(draft)
    await workspace.submit(draft)
    service.queryContinuation?.resume(returning: .init(rows: [["id": .string("old")]], nextCursor: nil))
    await read.value
    #expect(workspace.rows.isEmpty)
    #expect(await cache.page(key: "feed", connection: identity) == nil)
  }

  @Test func cursorReuseRequiresCompleteFreshSuccessfulPageAndFallsBackOnRefusal() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    var now = Date(timeIntervalSince1970: 1000)
    let service = EnrollmentFixture()
    service.rows = [["id": .string("one")]]
    service.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 1)]
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root), now: { now })
    try await workspace.connect(identity: fixture(), service: service)
    let query = RowQuery(table: "items", columns: ["id"], limit: 1)
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    #expect(service.queries.count == 1)
    now.addTimeInterval(61) // clock-driven invalidation also covers older invisible purges
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    #expect(service.queries.count == 2)
    service.nextCursor = "more"
    service.marks = ["items": .init(value: "2026-01-01T00:00:00.000Z", count: 2)]
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    #expect(service.queries.count == 4) // partial window must be refetched, including refill
    service.nextCursor = nil; service.queryError = .unavailable
    await workspace.load(query, key: "page")
    service.queryError = nil
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    #expect(service.queries.count == 6) // failed read never checkpoints the current mark
    service.markError = .forbidden
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "page")
    #expect(service.queries.count == 7)
    #expect(workspace.isOnline)
    service.markError = .revoked
    let draft = MediaDraft(input: "Keep this draft", intent: .save)
    try await workspace.keep(draft)
    await workspace.beginRefresh(tables: ["items"])
    #expect(workspace.connection == nil)
    #expect(workspace.rows.isEmpty)
    #expect(try await DraftStore(directory: root).load(connection: fixture()) == [draft])
  }

  @Test func arrivalsPreserveTheOriginalCursorOfABoundedPage() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = EnrollmentFixture()
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root), cache: cache)
    try await workspace.connect(identity: self.fixture(), service: fixture)
    let query = RowQuery(table: "items", columns: ["id", "hub_at", "deleted_at", "rank"],
      order: [.init(column: "rank", direction: "desc")], limit: 2)
    let first = "2026-01-01T00:00:01.000Z"
    let second = "2026-01-01T00:00:02.000Z"
    func row(_ id: String, _ rank: Int, _ arrival: String) -> CoreRow {
      ["id": .string(id), "rank": .number(Double(rank)), "hub_at": .string(arrival), "deleted_at": .null]
    }
    let top = row("one", 5, first)
    let boundary = row("two", 2, first)
    fixture.rows = [top, boundary]
    fixture.nextCursor = "server-cursor"
    fixture.marks = ["items": .init(value: first, count: 2)]
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "feed", useArrivals: true)

    let new = row("new", 5, second)
    let later = row("later", 1, second)
    fixture.marks = ["items": .init(value: second, count: 2)]
    fixture.arrivalPage = .init(rows: [top, boundary, new, later], nextCursor: nil)
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query, key: "feed", useArrivals: true)

    #expect(fixture.queries == [query])
    #expect(workspace.rows["feed"]?.rows == [new, top, boundary])
    #expect(workspace.rows["feed"]?.nextCursor == "server-cursor")
  }

  @Test func refreshedFeedOnlyQueriesTheNewlyReleasedTimeWindow() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = EnrollmentFixture()
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root), cache: cache)
    try await workspace.connect(identity: self.fixture(), service: fixture)
    let first = "2026-01-01T00:00:01.000Z"
    let second = "2026-01-01T00:00:02.000Z"
    let mark = "2026-01-01T00:00:00.000Z"
    let columns = ["id", "hub_at", "deleted_at", "published"]
    func query(by date: String) -> RowQuery {
      .init(table: "items", columns: columns, filter: FeedQueryPlan.all([
        FeedQueryPlan.predicate("deleted_at", "is_null", .bool(true)),
        FeedQueryPlan.any([FeedQueryPlan.predicate("published", "lte", .string(date))]),
      ]), limit: 50)
    }
    func row(_ id: String, _ date: String) -> CoreRow {
      ["id": .string(id), "hub_at": .string(mark), "published": .string(date), "deleted_at": .null]
    }
    fixture.marks = ["items": .init(value: mark, count: 2)]
    let old = row("old", first)
    let released = row("released", second)
    fixture.rows = [old]
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query(by: first), key: "feed", cacheKey: "timed-feed", useArrivals: true, releaseColumn: "published")
    fixture.rows = [old, released] // inclusive at the old release threshold
    await workspace.beginRefresh(tables: ["items"])
    await workspace.load(query(by: second), key: "feed", cacheKey: "timed-feed", useArrivals: true, releaseColumn: "published")

    #expect(fixture.queries.count == 2)
    #expect(fixture.queries.last?.filter != query(by: second).filter)
    #expect(fixture.queries.last?.filter == FeedQueryPlan.all([
      FeedQueryPlan.predicate("deleted_at", "is_null", .bool(true)),
      FeedQueryPlan.any([FeedQueryPlan.all([
        FeedQueryPlan.predicate("published", "gte", .string(first)),
        FeedQueryPlan.predicate("published", "lte", .string(second)),
      ])]),
    ]))
    #expect(fixture.arrivalRequests.isEmpty)
    #expect(workspace.rows["feed"]?.rows == [old, released])
  }

  @Test func lateReadAfterAccountSwitchCannotReplaceVisibleRows() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let first = DelayedService()
    let second = DelayedService()
    try await workspace.connect(identity: fixture(), service: first)
    let task = Task { await workspace.load(.init(table: "items", columns: ["id"]), key: "feed") }
    while first.queryContinuation == nil { await Task.yield() }
    try await workspace.connect(identity: fixture("two.example"), service: second)
    first.queryContinuation?.resume(
      returning: .init(rows: [["id": .string("private-old-account")]], nextCursor: nil))
    await task.value
    #expect(workspace.rows.isEmpty)
    #expect(workspace.connection?.endpoint.host == "two.example")
  }
  @Test func lateSaveAfterLogoutIsHiddenAndDraftSurvivesRestart() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftStore(directory: root)
    let workspace = MediaWorkspace(drafts: store)
    let service = DelayedService()
    let owner = try fixture()
    try await workspace.connect(identity: owner, service: service)
    let draft = MediaDraft(input: "Save this", intent: .save)
    try await workspace.keep(draft)
    let task = Task { await workspace.submit(draft) }
    while service.captureContinuation == nil { await Task.yield() }
    workspace.disconnect()
    service.captureContinuation?.resume(
      returning: .init(
        requestId: draft.id.uuidString.lowercased(), state: "saved",
        item: .init(kind: "article", id: "private")))
    await task.value
    #expect(workspace.drafts.isEmpty)
    #expect(workspace.captureReceipts.isEmpty)
    let next = MediaWorkspace(drafts: DraftStore(directory: root))
    try await next.connect(identity: owner, service: service)
    #expect(next.drafts == [draft])
    #expect(service.captureCount == 1)
  }
  @Test func offlineSubmissionAndConflictsPreserveExplicitDraft() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let service = DelayedService()
    try await workspace.connect(identity: fixture(), service: service)
    let edit = ConditionalEdit(
      table: "items", id: "one", values: ["saved": .bool(true)],
      expectedRevision: .init(updatedAt: "2026-01-01T00:00:00.000Z", hubAt: nil))
    let draft = MediaDraft(edit: edit)
    try await workspace.keep(draft)
    workspace.isOnline = false
    await workspace.submit(draft)
    #expect(service.patchCount == 0)
    #expect(workspace.drafts == [draft])
    workspace.isOnline = true
    service.patchError = .conflict
    await workspace.submit(draft)
    #expect(workspace.editStates[draft.id] == .conflict)
    #expect(workspace.drafts == [draft])
    service.patchError = .uncertain
    await workspace.submit(draft)
    #expect(workspace.editStates[draft.id] == .conflict)
    #expect(service.patchCount == 1)  // A conflict requires explicit reconciliation, never replay.
  }
  @Test func latePatchCannotShowSuccessInAnotherConnection() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let service = DelayedService()
    service.delayPatch = true
    try await workspace.connect(identity: fixture(), service: service)
    let draft = MediaDraft(
      edit: .init(
        table: "items", id: "one", values: ["saved": .bool(true)],
        expectedRevision: .init(updatedAt: "2026-01-01T00:00:00.000Z", hubAt: nil)))
    try await workspace.keep(draft)
    let task = Task { await workspace.submit(draft) }
    while service.patchContinuation == nil { await Task.yield() }
    try await workspace.connect(identity: fixture("two.example"), service: DelayedService())
    service.patchContinuation?.resume(
      returning: .init(
        id: "one", revision: .init(updatedAt: "2026-01-02T00:00:00.000Z", hubAt: nil)))
    await task.value
    #expect(workspace.editStates.isEmpty)
    #expect(workspace.drafts.isEmpty)
  }
  @Test func uncertainPatchReadbackRetainsCurrentAndRequestedValuesWithoutReplay() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let service = DelayedService()
    service.patchError = .uncertain
    try await workspace.connect(identity: fixture(), service: service)
    let draft = MediaDraft(
      edit: .init(
        table: "items", id: "one", values: ["saved": .bool(true)],
        expectedRevision: .init(updatedAt: "2026-01-01T00:00:00.000Z", hubAt: nil)))
    try await workspace.keep(draft)
    await workspace.submit(draft)
    #expect(workspace.editStates[draft.id] == .uncertain)
    let task = Task { await workspace.reconcile(draft) }
    while service.queryContinuation == nil { await Task.yield() }
    service.queryContinuation?.resume(
      returning: .init(rows: [["id": .string("one"), "saved": .bool(false)]], nextCursor: nil))
    await task.value
    #expect(workspace.currentValues[draft.id]?["saved"] == .bool(false))
    #expect(workspace.drafts == [draft])
    await workspace.submit(draft)
    #expect(service.patchCount == 1)
  }
  @Test func viewedPagesRecoverOfflineButRevocationNeverUsesCache() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let store = DraftStore(directory: root.appendingPathComponent("drafts"))
    let service = DelayedService()
    let query = RowQuery(table: "items", columns: ["id"])
    let first = MediaWorkspace(drafts: store, cache: cache)
    try await first.connect(identity: fixture(), service: service)
    let task = Task { await first.load(query, key: "feed") }
    while service.queryContinuation == nil { await Task.yield() }
    service.queryContinuation?.resume(
      returning: .init(rows: [["id": .string("one")]], nextCursor: "next"))
    await task.value
    let next = MediaWorkspace(drafts: store, cache: cache)
    try await next.connect(identity: fixture(), service: service)
    service.queryError = .unavailable
    await next.load(query, key: "feed")
    #expect(next.rows["feed"]?.rows.first?["id"] == .string("one"))
    #expect(next.cachedPages.contains("feed"))
    #expect(!next.isOnline)
    next.isOnline = true
    service.queryError = .revoked
    await next.load(query, key: "feed")
    #expect(next.rows.isEmpty)
    #expect(next.connection == nil)
    #expect(next.error == .revoked)
  }
  @Test(arguments: ["patch", "capture", "receipt", "readback"], [HubError.revoked, .profileChanged])
  func everyRevokedResponseLocksConnectionAndKeepsDraft(operation: String, reason: HubError) async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = MediaCache(directory: root.appendingPathComponent("cache"))
    let store = DraftStore(directory: root.appendingPathComponent("drafts"))
    let owner = try fixture()
    try await cache.store(.init(items: [], nextCursor: nil, rows: [["id": .string("private-row")]]), key: "prior", connection: owner)
    let service = DelayedService()
    let workspace = MediaWorkspace(drafts: store, cache: cache)
    try await workspace.connect(identity: owner, service: service)
    let edit = MediaDraft(edit: .init(table: "items", id: "one", values: ["saved": .bool(true)], expectedRevision: .init(updatedAt: "2026-01-01T00:00:00.000Z", hubAt: nil)))
    let draft = operation == "capture" || operation == "receipt" ? MediaDraft(input: "Save this", intent: .save) : edit
    try await workspace.keep(draft)
    switch operation {
    case "patch": service.patchError = reason; await workspace.submit(draft)
    case "capture": service.captureError = reason; await workspace.submit(draft)
    case "receipt": service.receiptError = reason; await workspace.reconcile(draft)
    default: service.queryError = reason; await workspace.reconcile(draft)
    }
    #expect(workspace.connection == nil)
    #expect(!workspace.isOnline)
    #expect(workspace.rows.isEmpty && workspace.drafts.isEmpty)
    #expect(workspace.error == reason)
    #expect(await cache.page(key: "prior", connection: owner) == nil)
    #expect(try await store.load(connection: owner) == [draft])
  }

}
