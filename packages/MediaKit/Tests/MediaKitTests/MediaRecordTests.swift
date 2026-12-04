import Foundation
import Testing

@testable import MediaKit

private func recordBinding(unit: DurationUnit? = .seconds) -> RecordBinding {
  .init(
    table: "clips",
    fields: [
      "id": "id", "title": "heading", "status": "state", "saved": "kept", "updatedAt": "updated_at",
      "hubAt": "hub_at", "deletedAt": "deleted_at", "sourceID": "parent", "release": "published",
      "duration": "length", "url": "link",
    ], statuses: ["Unseen": .notStarted, "Done": .finished], durationUnit: unit)
}
private var recordRow: CoreRow {
  [
    "id": .string("42"), "heading": .string("Example"), "state": .string("Unseen"),
    "kept": .number(0), "updated_at": .string("2026-01-01T00:00:00.000Z"), "hub_at": .null,
    "deleted_at": .null, "parent": .string("source"), "published": .string("2026-01-01"),
    "length": .number(120), "link": .string("https://example.test/item"),
  ]
}
@Test func runtimeFieldNamesUnitsAndReleasePrecisionArePreserved() throws {
  let record = try MediaRecord(kind: .youtubeVideo, row: recordRow, binding: recordBinding())
  #expect(record.item.durationMinutes == 2)
  #expect(record.item.release == .day(year: 2026, month: 1, day: 1))
  #expect(record.item.saved == false)
  #expect(record.item.source == .init(kind: .youtubeChannel, id: "source"))
  #expect(record.revision.hubAt == nil)
  #expect(
    try MediaRecord(kind: .youtubeVideo, row: recordRow, binding: recordBinding(unit: .minutes))
      .item.durationMinutes == 120)
  #expect(throws: (any Error).self) {
    try MediaRecord(kind: .youtubeVideo, row: recordRow, binding: recordBinding(unit: nil))
  }
}
@Test func malformedRowsDoNotInventSavedOrCompletedState() throws {
  for (key, value) in [
    ("kept", CoreJSONValue.string("true")), ("state", .string("unknown")),
    ("published", .string("2026-02-31")), ("length", .number(-1)),
  ] {
    var row = recordRow
    row[key] = value
    #expect(throws: (any Error).self) {
      try MediaRecord(kind: .youtubeVideo, row: row, binding: recordBinding())
    }
  }
  var row = recordRow
  row["link"] = .string("file:///private/item")
  #expect(try MediaRecord(kind: .youtubeVideo, row: row, binding: recordBinding()).item.url == nil)
  row["published"] = .null
  #expect(
    try MediaRecord(kind: .youtubeVideo, row: row, binding: recordBinding()).item.release == nil)
}
@Test func referenceMetadataAndExplicitDurationUnitValidate() throws {
  let binding = recordBinding()
  let scopes = Set(
    binding.fields.values.flatMap { ["tables:read:clips:\($0)", "catalog:read:clips:\($0)"] })
  let metadata = binding.fields.map { role, column in
    PropertyMetadata(
      column: column,
      type: role == "sourceID"
        ? "ref"
        : role == "duration"
          ? "int" : role == "saved" ? "bool" : role == "status" ? "select" : "text", readOnly: true,
      options: role == "status" ? ["Unseen", "Done"] : nil)
  }
  try MediaBindings(items: ["youtubeVideo": binding], sources: [:]).validate(
    scopes: scopes, metadata: ["clips": metadata])
}
@Test func seriesStatusIsAnOptionalRoleReadOnlyWhenBound() throws {
  var binding = recordBinding(unit: nil)
  binding.fields.removeValue(forKey: "duration")
  binding.fields.removeValue(forKey: "sourceID")
  var row = recordRow
  row["production"] = .string("Returning Series")
  #expect(try MediaRecord(kind: .tvShow, row: row, binding: binding).item.seriesStatus == nil)
  binding.fields["seriesStatus"] = "production"
  #expect(
    try MediaRecord(kind: .tvShow, row: row, binding: binding).item.seriesStatus
      == "Returning Series")
  row["production"] = .null
  #expect(try MediaRecord(kind: .tvShow, row: row, binding: binding).item.seriesStatus == nil)
  row["production"] = .number(1)
  #expect(throws: MediaRecordError.invalidField("seriesStatus")) {
    try MediaRecord(kind: .tvShow, row: row, binding: binding)
  }
}

@Test func tmdbMovieLinkUsesOnlyCanonicalMovieIDs() {
  let movie = MediaIdentity(kind: .movie, id: "42")
  #expect(movie.tmdbMovieURL?.absoluteString == "https://www.themoviedb.org/movie/42")
  #expect(MediaIdentity(kind: .tvShow, id: "42").tmdbMovieURL == nil)
  for id in ["", "0", "+42", "042", "42/watch", "42?other=1"] {
    #expect(MediaIdentity(kind: .movie, id: id).tmdbMovieURL == nil)
  }
}


@Test func trailerSearchEncodesATitleAndYearAsOneYouTubeParameter() throws {
  var binding = recordBinding()
  binding.fields.removeValue(forKey: "sourceID")
  var row = recordRow
  row["heading"] = .string("  Café 東京 & C++ / #1? = 100%  ")
  let movie = try MediaRecord(kind: .movie, row: row, binding: binding)
  let url = try #require(movie.youtubeTrailerSearchURL(binding: binding))
  #expect(url.absoluteString == "https://www.youtube.com/results?search_query=Caf%C3%A9%20%E6%9D%B1%E4%BA%AC%20%26%20C%2B%2B%20%2F%20%231%3F%20%3D%20100%25%202026%20official%20trailer")
  let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
  #expect(components.queryItems == [URLQueryItem(name: "search_query", value: "Café 東京 & C++ / #1? = 100% 2026 official trailer")])
}

@Test func trailerSearchUsesUsableMovieTitlesWithOrWithoutAReleaseYear() throws {
  var binding = recordBinding()
  binding.fields.removeValue(forKey: "sourceID")
  var row = recordRow
  row["heading"] = .string("Untitled")
  row["published"] = .null
  let movie = try MediaRecord(kind: .movie, row: row, binding: binding)
  #expect(movie.youtubeTrailerSearchURL(binding: binding)?.absoluteString == "https://www.youtube.com/results?search_query=Untitled%20official%20trailer")
  row["published"] = .string("2024-01-01T00:00:00+01:00")
  let timed = try MediaRecord(kind: .movie, row: row, binding: binding)
  #expect(timed.youtubeTrailerSearchURL(binding: binding)?.absoluteString == "https://www.youtube.com/results?search_query=Untitled%202023%20official%20trailer")
  for title: CoreJSONValue in [.null, .string(""), .string(" \t\n ")] {
    row["heading"] = title
    let unnamed = try MediaRecord(kind: .movie, row: row, binding: binding)
    #expect(unnamed.youtubeTrailerSearchURL(binding: binding) == nil)
  }
  row["heading"] = .string("TV series")
  let show = try MediaRecord(kind: .tvShow, row: row, binding: binding)
  #expect(show.youtubeTrailerSearchURL(binding: binding) == nil)

  row["deleted_at"] = .string("2026-01-01T00:00:00.000Z")
  let deleted = try MediaRecord(kind: .movie, row: row, binding: binding)
  #expect(deleted.youtubeTrailerSearchURL(binding: binding) == nil)
}
