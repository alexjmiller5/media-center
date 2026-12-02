import Foundation
import Testing
@testable import MediaKit

@Suite @MainActor struct AvailabilityIntegrationTests {
  @Test func legacyPreferencesDecodeWithoutChangingAnyFilters() throws {
    let data = Data(#"{"kinds":[],"sources":[],"statuses":[],"includeShorts":true,"search":"","sort":"recommended"}"#.utf8)
    let decoded = try JSONDecoder().decode(FeedPreferences.self, from: data)
    #expect(decoded.availability == nil)
  }
  @Test func availabilityReadsDoNotWriteAndOnlyExplicitCountrySelectionRequestsCoverage() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try SyntheticMediaService(streaming: true)
    let workspace = MediaWorkspace(drafts: DraftStore(directory: directory))
    try await workspace.connect(identity: service.connection.identity, service: service)
    let library = MediaLibrary(connection: service.connection, workspace: workspace, now: service.now)
    await library.refresh()
    #expect(library.availabilityRegions.count == 2)
    #expect(service.writeAttempts == 0)
    #expect(await library.selectAvailabilityRegion("US"))
    #expect(service.writeAttempts == 1)
    await library.refresh()
    let show = MediaIdentity(kind: .tvShow, id: "show-one")
    #expect(library.availabilityState(for: show).snapshot?.offers.first?.type == .subscription)
    library.preferences.availability?.offerTypes = [.rent]
    #expect(!library.cards.contains { $0.identity == show })
    library.preferences.availability?.offerTypes = [.subscription]
    #expect(library.cards.contains { $0.identity == show })
    #expect(await library.selectAvailabilityRegion("GB"))
    await library.refresh()
    #expect(library.availabilityState(for: show).snapshot?.offers.first?.type == .rent)
    #expect(!library.cards.contains { $0.identity == show })
    #expect(service.tables["series"]?.first?["state"] == .string("Finished"))
    #expect(service.writeAttempts == 2)
    #expect(!(await library.selectAvailabilityRegion("XX")))
    #expect(service.writeAttempts == 2)
  }
  @Test func availabilityBindingsRejectMissingReadGrants() throws {
    let service = try SyntheticMediaService(streaming: true)
    let connection = service.connection
    try connection.bindings.validate(scopes: Set(connection.session.scopes), metadata: connection.metadata)
    let region = try #require(connection.bindings.availability?.regions)
    #expect(throws: BindingError.self) {
      try connection.bindings.validate(scopes: Set(connection.session.scopes).subtracting(["tables:read:\(region.table):\(region.fields["name"]!)"]), metadata: connection.metadata)
    }
  }
}

@MainActor private final class AvailabilityReadGate: MediaService {
  let base = try! SyntheticMediaService(streaming: true)
  var pending: CheckedContinuation<Void, Never>?
  private var paused = false
  func query(_ query: RowQuery) async throws -> RowPage {
    let text = String(decoding: try JSONEncoder().encode(query), as: UTF8.self)
    if query.table == "observations", text.contains("show-one"), !paused {
      paused = true
      await withCheckedContinuation { pending = $0 }
    }
    return try await base.query(query)
  }
  func patch(_ edit: ConditionalEdit) async throws -> PatchReceipt { try await base.patch(edit) }
  func submitCapture(_ request: CaptureRequest) async throws -> CaptureReceipt { try await base.submitCapture(request) }
  func captureReceipt(id: String) async throws -> CaptureReceipt { try await base.captureReceipt(id: id) }
  func close() { base.close() }
}

@MainActor @Test func separateTitleAvailabilityReadsDoNotCancelEachOther() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let service = AvailabilityReadGate()
  let workspace = MediaWorkspace(drafts: DraftStore(directory: directory))
  try await workspace.connect(identity: service.base.connection.identity, service: service)
  let streaming = AvailabilityLibrary(connection: service.base.connection, workspace: workspace)
  await streaming.loadCatalog()
  let show = MediaIdentity(kind: .tvShow, id: "show-one")
  let first = Task { await streaming.load([show], region: "US") }
  for _ in 0..<1000 where service.pending == nil { await Task.yield() }
  try #require(service.pending != nil)
  await streaming.load([.init(kind: .tvShow, id: "show-two")], region: "US")
  service.pending?.resume(); service.pending = nil
  await first.value
  #expect(streaming.state(for: show, region: "US", now: service.base.now).snapshot != nil)
}
