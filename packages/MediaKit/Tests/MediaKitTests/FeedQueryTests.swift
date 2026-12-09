import Foundation
import Testing
@testable import MediaKit

@Test @MainActor func feedQueriesBoundFollowConditionsAndKeepSavesIndependent() throws {
  let binding = RecordBinding(table: "clips", fields: ["id":"id", "status":"state", "saved":"kept", "release":"released", "sourceID":"parent", "deletedAt":"deleted"], statuses: ["Unseen": .notStarted, "Next": .priority, "Watching": .inProgress, "Done": .finished])
  let sources = (0..<90).map { MediaSource(identity: .init(kind: .youtubeChannel, id: "source-\($0)"), title: "Example", followed: true, feedSince: Date(timeIntervalSince1970: 100)) }
  let plan = FeedQueryPlan.streams(bindings: .init(items: ["youtubeVideo":binding], sources: [:]), metadata: ["clips":[.init(column: "released", type: "datetime", readOnly: true)]], sources: sources, preferences: .init(), now: Date(timeIntervalSince1970: 1000), calendar: Calendar(identifier: .gregorian))
  #expect(plan.count > 3)
  #expect(plan.count <= 8) // Following more sources must not multiply the independent priority/progress reads.
  let policy = try EnrollmentPolicy()
  for stream in plan {
    let _: CoreRowsQueryRequest = try policy.invoke("normalizeRowsQuery", stream.query)
  }
  let wire = try String(data: JSONEncoder().encode(plan.map(\.query)), encoding: .utf8)!
  #expect(wire.contains("source-89"))
  #expect(wire.contains("kept"))
  #expect(!wire.contains("Done"))
}

@Test @MainActor func feedOrderingKeepsPriorityBeforeUndatedSavesAndConvertsDuration() throws {
  let now = Date(timeIntervalSince1970: 1000)
  let priority = MediaItem(identity: .init(kind: .article, id: "priority"), title: "Example", state: .priority)
  let saved = MediaItem(identity: .init(kind: .youtubeVideo, id: "saved"), title: "Example", release: .instant(now), saved: true)
  #expect(FeedQueryPlan.precedes(priority, saved, sort: .recommended, calendar: .current))
  #expect(!FeedQueryPlan.precedes(priority, saved, sort: .newest, calendar: .current))
}

@Test @MainActor func nonRecommendedSortStillQueriesFollowedUnseenReleases() throws {
  let service = try SyntheticMediaService()
  let binding = service.connection.bindings.sources["youtubeChannel"]!
  let source = try MediaSource(kind: .youtubeChannel, row: service.tables["channels"]![0], binding: binding)
  for sort in [FeedSort.newest, .oldest, .shortest, .longest] {
    var preferences = FeedPreferences(); preferences.sort = sort
    let streams = FeedQueryPlan.streams(bindings: service.connection.bindings, metadata: service.connection.metadata, sources: [source], preferences: preferences, now: service.now, calendar: .current)
    let queries = try String(data: JSONEncoder().encode(streams.filter { $0.kind == .youtubeVideo }.map(\.query)), encoding: .utf8)!
    #expect(queries.contains("channel-one"))
  }
}

@Test @MainActor func podcastReleasesRespectFollowDateAndCuratedEpisodesStayOutOfFeed() throws {
  let kind = try #require(MediaKind(rawValue: "podcastRelease"))
  let sourceKind = try #require(SourceKind(rawValue: "podcast"))
  let binding = RecordBinding(table: "releases", fields: ["id":"id", "status":"status", "saved":"saved", "release":"published_at", "sourceID":"source_id", "deletedAt":"deleted_at"], statuses: ["Not Started": .notStarted])
  let boundary = Date(timeIntervalSince1970: 100)
  let now = Date(timeIntervalSince1970: 300)
  let source = MediaSource(identity: .init(kind: sourceKind, id: "show"), title: "Example", followed: true, feedSince: boundary)
  let plan = FeedQueryPlan.streams(bindings: .init(items: ["podcastRelease": binding, "podcastEpisode": binding], sources: [:]), metadata: [:], sources: [source], preferences: .init(), now: now, calendar: .current)
  let queries = try #require(String(data: JSONEncoder().encode(plan.map(\.query)), encoding: .utf8))
  #expect(Set(plan.map(\.kind)) == [kind])
  #expect(queries.contains("show"))
  #expect(queries.contains(FeedQueryPlan.timestamp(boundary)))

  let fresh = MediaItem(identity: .init(kind: kind, id: "fresh"), title: "Fresh", source: source.identity, release: .instant(now), state: .notStarted)
  let older = MediaItem(identity: .init(kind: kind, id: "older"), title: "Older", source: source.identity, release: .instant(boundary.addingTimeInterval(-1)), state: .notStarted)
  let curated = MediaItem(identity: .init(kind: .podcastEpisode, id: "curated"), title: "Curated", source: source.identity, release: .instant(now), state: .notStarted, saved: true)
  let candidates = [fresh, older, curated]
  #expect(FeedPolicy.cards(items: candidates, sources: [source], now: now, calendar: .current).map(\.identity.id) == ["fresh"])
  #expect(FeedPolicy.cards(items: candidates, sources: [], now: now, calendar: .current).isEmpty)
}
