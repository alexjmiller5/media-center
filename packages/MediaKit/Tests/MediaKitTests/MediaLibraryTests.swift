import Foundation
import Testing
@testable import MediaKit

@Suite @MainActor struct MediaLibraryTests {
  @Test func refreshingKeepsVisibleCardsUntilReplacementArrives() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)
    await library.refresh()
    let before = library.cards
    #expect(!before.isEmpty)
    service.pause = true
    let refresh = Task { await library.refresh() }
    while service.pending == nil { await Task.yield() }
    #expect(library.loading)
    #expect(library.cards.map(\.identity) == before.map(\.identity))
    service.pending?.resume(); service.pending = nil
    await refresh.value
    #expect(library.cards.map(\.identity) == before.map(\.identity))
    #expect(!library.loading)
    #expect(service.base.writeAttempts == 0)
  }

  @Test func emptyRefreshReplacesOldCardsAndFailedRefreshPreservesThem() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)
    await library.refresh()
    #expect(!library.visible.isEmpty)
    service.base.offline = true
    await library.refresh()
    #expect(!library.visible.isEmpty)
    #expect(library.incomplete)
    #expect(!workspace.isOnline)
    service.empty = true
    await library.refresh()
    #expect(library.visible.isEmpty)
    #expect(library.cards.isEmpty)
    #expect(workspace.isOnline)
    #expect(service.base.writeAttempts == 0)
  }

  @Test func changedFiltersDoNotKeepCardsFromThePreviousView() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)
    await library.refresh()
    #expect(!library.visible.isEmpty)
    library.preferences.includeShorts.toggle()
    service.pause = true
    let refresh = Task { await library.refresh() }
    while service.pending == nil { await Task.yield() }
    #expect(library.visible.isEmpty)
    service.pending?.resume(); service.pending = nil
    await refresh.value
    #expect(!library.visible.isEmpty)
  }

  @Test func applyingUnchangedFiltersDoesNotReadAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)
    await library.refresh()
    let initialQueries = service.queriedTables.count
    #expect(initialQueries > 0)
    await library.applyFilters()
    #expect(service.queriedTables.count == initialQueries)
    #expect(!library.visible.isEmpty)
  }

  @Test func applyingKindFilterKeepsMatchingCardsAndSkipsUnrelatedTables() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)
    await library.refresh()
    library.preferences.kinds = [.youtubeVideo]
    let matching = library.cards.map(\.identity)
    #expect(!matching.isEmpty)
    service.queriedTables = []
    service.pause = true
    let refresh = Task { await library.applyFilters() }
    while service.pending == nil { await Task.yield() }
    #expect(library.cards.map(\.identity) == matching)
    service.pending?.resume()
    await refresh.value
    #expect(Set(service.queriedTables).isSubset(of: ["videos"]))
    #expect(library.cards.map(\.identity) == matching)
  }

  @Test func nextEpisodeLookupsOverlapWithoutExceedingFourReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try PausedLibraryService()
    service.extraShows = 5
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.base.connection.identity, service: service)
    let library = MediaLibrary(connection: service.base.connection, workspace: workspace, now: service.base.now)

    await library.refresh()

    #expect(service.nextEpisodeReads == 6)
    #expect(service.peakNextEpisodeReads == 4)
    #expect(library.cards.first { $0.identity.id == "show-one" }?.nextEpisode?.title == "First light")
    #expect(library.cards.filter { $0.identity.id.hasPrefix("extra-show-") }.count == 5)
    #expect(!library.incomplete)
  }

  @Test func explicitActionsAndPartialBulkReceipts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    #expect(library.cards.contains { $0.title == "North Shore" })
    #expect(library.cards.first { $0.title == "North Shore" }?.nextEpisode?.title == "First light")
    let video = MediaIdentity(kind: .youtubeVideo, id: "video-one")
    library.opened(video)
    library.leaveUnchanged()
    #expect(service.writeCount == 0)
    await library.loadEpisodes(showID: "show-one")
    let preview = library.airedEpisodes(season: 1, showID: "show-one")
    #expect(preview.count == 2)
    await library.finish(preview)
    #expect(library.bulkResults.filter(\.committed).count == 1)
    #expect(library.bulkResults.first { !$0.committed }?.title == "Second tide")
    #expect(service.tables["series"]?.first?["state"] == .string("Finished"))
    #expect(service.tables["episodes"]?.last?["state"] == .string("Unseen"))
  }
  @Test func saveIsIndependentOfConsumptionAndCaptureRefreshesFeed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let video = MediaIdentity(kind: .youtubeVideo, id: "video-one")
    #expect(await library.edit(video, role: "saved", value: .bool(true)))
    #expect(service.tables["videos"]?.first?["state"] == .string("Unseen"))
    #expect(!library.canEdit(video, role: "title"))
    let draft = MediaDraft(input: "https://example.test/new", intent: .save)
    await library.capture(draft)
    #expect(workspace.captureReceipts[draft.id]?.state == "saved")
    #expect(library.cards.contains { $0.title == "A newly saved article" })
  }
  @Test func followingUsesCurrentRevisionAndActivationBoundary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let source = SourceIdentity(kind: .youtubeChannel, id: "channel-one")
    #expect(await library.follow(source, value: false))
    #expect(service.tables["channels"]?.first?["followed"] == .bool(false))
    #expect(await library.follow(source, value: true))
    #expect(service.tables["channels"]?.first?["since"] == .string(FeedQueryPlan.timestamp(service.now)))
    #expect(service.tables["videos"]?.first?["state"] == .string("Unseen"))
    #expect(!library.cards.contains { $0.identity.kind == .youtubeVideo })
  }
  @Test func finishWithoutADatePreservesUnknownAndKnownDates() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let video = MediaIdentity(kind: .youtubeVideo, id: "video-one")
    await library.finish([try #require(library.records[video]?.item)])
    #expect(service.tables["videos"]?.first?["state"] == .string("Finished"))
    #expect(service.tables["videos"]?.first?["completed"] == .null)
    let actual = service.now.addingTimeInterval(-86400 * 90)
    #expect(await library.setConsumption(video, status: "Finished", date: actual))
    let known = service.tables["videos"]?.first?["completed"]
    await library.finish([try #require(library.records[video]?.item)])
    #expect(service.tables["videos"]?.first?["completed"] == known)
    #expect(await library.setConsumption(video, status: "Finished", date: nil))
    #expect(service.tables["videos"]?.first?["completed"] == .null)
    #expect(service.tables["videos"]?.first?["kept"] == .bool(false))
  }
  @Test func consumptionStatusAndDateShareOneConditionalPatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let video = MediaIdentity(kind: .youtubeVideo, id: "video-one")
    #expect(await library.setConsumption(video, status: "Finished", date: service.now))
    #expect(service.writeCount == 1)
    #expect(service.tables["videos"]?.first?["state"] == .string("Finished"))
    #expect(service.tables["videos"]?.first?["completed"] == .string(FeedQueryPlan.day(service.now, calendar: .current)))
    #expect(service.tables["videos"]?.first?["kept"] == .bool(false))
  }
  @Test func userFieldsApplyTogetherAndRejectSourceFacts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let video = MediaIdentity(kind: .youtubeVideo, id: "video-one")
    #expect(!(await library.editFields(video, values: ["note": .string("Keep"), "title": .string("Changed")])))
    #expect(service.writeCount == 0)
    #expect(await library.editFields(video, values: ["note": .string("Keep"), "tags": .string("[\"For later\"]")]))
    #expect(service.writeCount == 1)
    #expect(library.records[video]?.row["notes"] == .string("Keep"))
    #expect(library.records[video]?.item.status == "Unseen")
  }

  @Test func followingUsesActionTimeAfterAppHasBeenOpen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    var current = service.now
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: current)
    await library.refresh()
    current.addTimeInterval(3600)
    #expect(await library.follow(.init(kind: .youtubeChannel, id: "channel-one"), value: true))
    #expect(service.tables["channels"]?.first?["since"] == .string(FeedQueryPlan.timestamp(current)))
  }

  @Test func filtersPersistLocallyWithoutChangingRecords() async throws {
    let name = "org.example.media-center.preferences." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let first = MediaLibrary(connection: service.connection, workspace: workspace, defaults: defaults)
    first.preferences.kinds = [.article]
    first.preferences.includeShorts = false
    let second = MediaLibrary(connection: service.connection, workspace: workspace, defaults: defaults)
    #expect(second.preferences.kinds == [.article])
    #expect(!second.preferences.includeShorts)
    #expect(service.writeCount == 0)
  }

  @Test func showDetailsReadFullParentWithoutChangingItsStatus() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    let show = MediaIdentity(kind: .tvShow, id: "show-one")
    #expect(library.records[show] == nil)
    await library.loadDetail(show)
    #expect(library.records[show]?.item.status == "Finished")
    #expect(library.canEdit(show, role: "note"))
    #expect(service.writeCount == 0)
  }

  @Test func rejectedCapturePreservationDoesNotSubmitOrReplacePriorDraft() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    let prior = MediaDraft(input: "https://example.test/keep", intent: .save)
    try await workspace.keep(prior)
    let oversized = MediaDraft(id: prior.id, input: String(repeating: "x", count: 140 * 1024), intent: .save)
    #expect(await library.capture(oversized) == false)
    #expect(workspace.drafts == [prior])
    #expect(service.writeCount == 0)
  }

  @Test func sourceFeedStartEditsDoNotChangeCatalogConsumption() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    #expect(library.cards.contains { $0.identity == .init(kind: .youtubeVideo, id: "video-one") })
    #expect(await library.setFeedStart(.init(kind: .youtubeChannel, id: "channel-one"), date: service.now))
    #expect(service.tables["channels"]?.first?["since"] == .string(FeedQueryPlan.timestamp(service.now)))
    #expect(service.tables["channels"]?.first?["followed"] == .bool(true))
    #expect(service.tables["videos"]?.first?["state"] == .string("Unseen"))
    #expect(!library.cards.contains { $0.identity == .init(kind: .youtubeVideo, id: "video-one") })
  }

  @Test func libraryUsesTheSameSourceSearchAndFiltersAsFeed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    library.section = .library
    await library.refresh()
    library.preferences.search = "  low tide studio  "
    #expect(library.matchingItems.map(\.identity) == [.init(kind: .youtubeVideo, id: "video-one")])
    library.preferences.search = ""
    library.preferences.statuses = ["Finished"]
    #expect(!library.matchingItems.isEmpty)
    #expect(library.matchingItems.allSatisfy { $0.status == "Finished" })
    library.preferences.sources = [.init(kind: .youtubeChannel, id: "channel-one")]
    #expect(library.matchingItems.isEmpty)
    library.preferences.statuses = []
    #expect(library.matchingItems.map(\.identity) == [.init(kind: .youtubeVideo, id: "video-one")])
    #expect(service.writeCount == 0)
  }

  @Test func selectedSavesKeepConsumptionAndShowFollowsAndReportPartialFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    await library.loadEpisodes(showID: "show-one")
    let show = MediaIdentity(kind: .tvShow, id: "show-one")
    let first = MediaIdentity(kind: .tvEpisode, id: "episode-one")
    let second = MediaIdentity(kind: .tvEpisode, id: "episode-two")
    let results = await library.save([show, first, second, first], value: true)
    #expect(results.map(\.id) == [show, first, second])
    #expect(results.map(\.committed) == [true, true, false])
    #expect(service.writeCount == 3)
    #expect(service.tables["series"]?.first?["kept"] == .bool(true))
    #expect(service.tables["series"]?.first?["state"] == .string("Finished"))
    #expect(service.tables["series"]?.first?["followed"] == .bool(true))
    #expect(service.tables["episodes"]?[0]["state"] == .string("Unseen"))
    #expect(service.tables["episodes"]?[1]["kept"] == .bool(false))
  }

}

/// Delays a real synthetic read so the regression observes the UI model mid-refresh.
@MainActor private final class PausedLibraryService: MediaService {
  let base: SyntheticMediaService
  var queriedTables: [String] = []
  var pause = false
  var empty = false
  var pending: CheckedContinuation<Void, Never>?
  var extraShows = 0
  var nextEpisodeReads = 0
  var peakNextEpisodeReads = 0
  private var activeNextEpisodeReads = 0
  init() throws { base = try SyntheticMediaService() }
  func query(_ request: RowQuery) async throws -> RowPage {
    queriedTables.append(request.table)
    if pause {
      pause = false
      await withCheckedContinuation { pending = $0 }
    }
    if empty { return .init(rows: [], nextCursor: nil) }
    if extraShows > 0, request.table == "episodes", request.limit == 1 {
      nextEpisodeReads += 1
      activeNextEpisodeReads += 1
      peakNextEpisodeReads = max(peakNextEpisodeReads, activeNextEpisodeReads)
      defer { activeNextEpisodeReads -= 1 }
      try await Task.sleep(for: .milliseconds(40))
      return try await base.query(request)
    }
    let page = try await base.query(request)
    if extraShows > 0, request.table == "series", request.columns.contains("state"),
      let model = base.tables["series"]?.first, case .object(let filter)? = request.filter,
      case .array(let clauses)? = filter["and"],
      clauses.contains(FeedQueryPlan.predicate("state", "in", .array([.string("Next")]))) {
      let newShows: [CoreRow] = (1...extraShows).map { index in
        model.merging(["id": .string("extra-show-\(index)"), "state": .string("Next")]) { _, value in value }
      }
      return .init(rows: page.rows + newShows, nextCursor: page.nextCursor)
    }
    return page
  }
  func patch(_ edit: ConditionalEdit) async throws -> PatchReceipt { try await base.patch(edit) }
  func submitCapture(_ request: CaptureRequest) async throws -> CaptureReceipt { try await base.submitCapture(request) }
  func captureReceipt(id: String) async throws -> CaptureReceipt { try await base.captureReceipt(id: id) }
  func close() { base.close() }
}
