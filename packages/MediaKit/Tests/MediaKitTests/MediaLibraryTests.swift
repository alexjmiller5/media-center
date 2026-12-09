import Foundation
import Testing
@testable import MediaKit

@Suite @MainActor struct MediaLibraryTests {
  @Test func libraryKindFiltersReplanBeyondTheFirstMixedPage() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService(libraryCatalog: true)
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    let bookKind = try #require(MediaKind(rawValue: "book"))
    let bookID = MediaIdentity(kind: bookKind, id: "book-one")
    library.section = .library
    await library.refresh()
    #expect(library.visible.count == 50)
    #expect(library.hasMore)
    #expect(!library.matchingItems.contains { $0.identity == bookID })

    library.preferences.kinds = [bookKind]
    await library.applyFilters()
    #expect(library.matchingItems.map(\.identity) == [bookID])
    #expect(!library.hasMore)

    library.preferences.kinds = [.article]
    await library.applyFilters()
    #expect(library.matchingItems.count == 50)
    #expect(library.matchingItems.allSatisfy { $0.identity.kind == .article })
    #expect(library.hasMore)
    await library.loadMore()
    #expect(library.matchingItems.count == 53)
    #expect(!library.hasMore)

    library.preferences.kinds = []
    await library.applyFilters()
    #expect(library.matchingItems.count == 50)
    await library.loadMore()
    #expect(library.matchingItems.contains { $0.identity == bookID })
    #expect(library.matchingItems.contains { $0.identity == .init(kind: .article, id: "article-history") })
    #expect(library.matchingItems.contains { $0.identity == .init(kind: .podcastEpisode, id: "podcast-one") })
    #expect(!library.hasMore)
  }

  @Test(arguments: ["book", "podcastEpisode"])
  func libraryOnlyDetailsNeverAdmitToFeedOrMutate(role: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService(libraryCatalog: true)
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let base = service.connection
    let binding = try #require(base.bindings.items[role])
    // Exercise the model guard even if presented with a stale connection that permits a patch.
    var session = base.session
    session.scopes.append(contentsOf: ["state", "completed"].map { "tables:patch:\(binding.table):\($0)" })
    var metadata = base.metadata
    metadata[binding.table] = try #require(metadata[binding.table]).map { property in
      var property = property
      if ["state", "completed"].contains(property.column) { property.readOnly = false }
      return property
    }
    let connection = MediaConnection(identity: base.identity, session: session, bindings: base.bindings,
      metadata: metadata, capabilities: base.capabilities)
    try await workspace.connect(identity: connection.identity, service: service)
    let library = MediaLibrary(connection: connection, workspace: workspace, now: service.now)
    let kind = try #require(MediaKind(rawValue: role))
    let id = MediaIdentity(kind: kind, id: role == "book" ? "book-one" : "podcast-one")
    let before = service.tables

    let streams = FeedQueryPlan.streams(
      bindings: service.connection.bindings, metadata: service.connection.metadata,
      sources: [], preferences: .init(), now: service.now, calendar: .current)
    #expect(!streams.contains { $0.kind == kind })
    await library.refresh()
    #expect(!library.visible.contains { $0.identity.kind == kind })
    #expect(!library.cards.contains { $0.identity.kind == kind })

    library.section = .library
    library.preferences.kinds = [kind]
    await library.applyFilters()
    await library.loadDetail(id)
    let item = try #require(library.records[id]?.item)
    #expect(item.url?.absoluteString == (role == "book" ? nil : "https://example.test/podcast-one"))
    #expect(FeedPolicy.eligible(item: item, source: nil, now: service.now, calendar: .current).isEmpty)
    library.opened(id)
    #expect(library.review == nil)
    #expect(!library.canEdit(id, role: "status"))
    #expect(!(await library.setConsumption(id, status: "Finished", date: service.now)))
    #expect((await library.save([id], value: true)).map(\.committed) == [false])
    #expect(workspace.drafts.isEmpty)
    #expect(service.writeAttempts == 0)
    #expect(service.tables == before)
  }

  @Test func anActiveFrequentlyWatchedPresetRestoresSeparatelyFromManualFilters() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = try SyntheticMediaService()
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    let connection = service.connection
    try await workspace.connect(identity: connection.identity, service: service)
    let channel = SourceIdentity(kind: .youtubeChannel, id: "channel-one")
    let publisher = SourceIdentity(kind: .feed, id: "publisher-one")
    let original = service.tables
    var manual = FeedPreferences()
    manual.sources = [publisher]
    let json = try JSONEncoder().encode(manual)
    var disk = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let channels = try JSONSerialization.jsonObject(with: JSONEncoder().encode([channel]))
    disk["frequentlyWatched"] = ["sources": channels, "active": true]
    defaults.set(try JSONSerialization.data(withJSONObject: disk), forKey: "feed." + connection.identity.storageKey)

    let library = MediaLibrary(connection: connection, workspace: workspace, now: service.now, defaults: defaults)
    await library.refresh()
    #expect(library.cards.map(\.identity) == [.init(kind: .youtubeVideo, id: "video-one")])
    #expect(library.preferences.sources == [publisher])

    library.setFrequentlyWatchedActive(false)
    await library.applyFilters()
    #expect(library.cards.map(\.identity) == [.init(kind: .article, id: "article-one")])

    library.preferences.sources = [channel, publisher]
    library.saveFrequentlyWatchedSelection()
    #expect(library.preferences.frequentlyWatched?.sources == [channel])
    library.preferences.sources = [publisher]
    library.setFrequentlyWatchedActive(true)
    await library.applyFilters()
    #expect(library.cards.map(\.identity) == [.init(kind: .youtubeVideo, id: "video-one")])
    let relaunched = MediaLibrary(connection: connection, workspace: workspace, now: service.now, defaults: defaults)
    await relaunched.refresh()
    #expect(relaunched.cards.map(\.identity) == [.init(kind: .youtubeVideo, id: "video-one")])
    #expect(relaunched.preferences.sources == [publisher])
    relaunched.setFrequentlyWatchedActive(false)
    await relaunched.applyFilters()
    #expect(relaunched.cards.map(\.identity) == [.init(kind: .article, id: "article-one")])
    #expect(relaunched.preferences.frequentlyWatched?.sources == [channel])
    #expect(service.writeAttempts == 0)
    #expect(service.tables == original)
  }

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
  @Test func resolvingTrailerLinkKeepsAnEditableMovieOutOfConsumptionReview() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = EnrollmentFixture()
    fixture.itemRole = "movie"
    fixture.binding.fields["consumedAt"] = "watched"
    fixture.writableColumns = ["status", "saved", "watched"]
    fixture.extraScopes = ["tables:patch:items:status", "tables:patch:items:saved", "tables:patch:items:watched"]
    let original: CoreRow = [
      "id": .string("42"), "title": .string("Example Film"), "status": .string("Unseen"),
      "saved": .bool(true), "watched": .string("2025-06-01"),
      "updated_at": .string("2025-06-01T00:00:00.000Z"), "hub_at": .null, "deleted_at": .null,
    ]
    fixture.rows = [original]
    let enrollment = try EnrollmentSession(store: MemoryCredentialStore(), factory: { _, token in
      fixture.token = token
      return fixture
    })
    _ = try enrollment.begin(endpoint: #require(URL(string: "https://example.test")), name: "Fixture")
    await enrollment.poll()
    let connection = try #require(enrollment.connection)
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: connection.identity, service: fixture)
    let library = MediaLibrary(connection: connection, workspace: workspace)
    let id = MediaIdentity(kind: .movie, id: "42")
    await library.loadDetail(id)
    #expect(library.canEdit(id, role: "status"))
    let record = try #require(library.records[id])
    let binding = try #require(connection.bindings.items[id.kind.rawValue])
    #expect(record.youtubeTrailerSearchURL(binding: binding)?.absoluteString == "https://www.youtube.com/results?search_query=Example%20Film%20official%20trailer")
    #expect(library.review == nil)
    #expect(library.records[id]?.row == original)
    #expect(workspace.drafts.isEmpty)
    #expect(fixture.writeAttempts == 0)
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

extension MediaLibraryTests {
  @Test func podcastFollowShowsNewReleaseWithoutEditingListeningHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = try SyntheticMediaService(libraryCatalog: true, podcastSources: true)
    let workspace = MediaWorkspace(drafts: DraftStore(directory: root))
    try await workspace.connect(identity: service.connection.identity, service: service)
    var clock = service.now
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: clock)
    let source = SourceIdentity(kind: .podcast, id: "podcast-source")
    let curated = service.tables["podcasts"]
    await library.refresh()
    #expect(library.cards.allSatisfy { $0.identity.kind != .podcastRelease })
    let recent = try await library.recentPodcastReleases(source)
    #expect(Set(recent.map(\.identity.id)) == ["release-new", "release-old"])

    #expect(await library.follow(source, value: true))
    #expect(service.tables["podcast_sources"]?.first?["since"] == .string(FeedQueryPlan.timestamp(service.now)))
    clock = service.now.addingTimeInterval(60)
    await library.refresh()
    #expect(library.cards.filter { $0.identity.kind == .podcastRelease }.map(\.identity.id) == ["release-new"])
    let release = MediaIdentity(kind: .podcastRelease, id: "release-new")
    library.opened(release)
    #expect(library.review == nil)
    #expect(!(await library.edit(release, role: "status", value: .string("Finished"))))
    #expect(await library.follow(source, value: false))
    #expect(library.cards.allSatisfy { $0.identity.kind != .podcastRelease })
    #expect(service.tables["podcasts"] == curated)
    #expect(service.writeAttempts == 2)
  }
}
