import Foundation
import Testing

@testable import MediaKit

@Suite @MainActor struct EnrollmentSessionTests {
  private func configureLegacyPodcast(_ fixture: EnrollmentFixture, profile: String) {
    fixture.profile = profile
    fixture.itemRole = "podcastEpisode"
    fixture.binding.table = "podcast_episodes"
    fixture.binding.fields.merge(["consumedAt": "date_listened", "note": "note", "tags": "tags"]) { _, new in new }
    fixture.writableColumns = ["date_listened", "note", "saved", "status", "tags"]
    fixture.extraScopes = fixture.writableColumns.sorted().map { "tables:patch:podcast_episodes:\($0)" }
  }

  @Test(arguments: ["media-center", "media-center-streaming", "media-center-streaming-stills"])
  func existingPodcastCredentialsSurviveStartupWithoutWritableLibraryActions(profile: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = EnrollmentFixture()
    configureLegacyPodcast(fixture, profile: profile)
    fixture.token = "synthetic-existing-device"
    let id = MediaIdentity(kind: .podcastEpisode, id: "episode-one")
    let row: CoreRow = [
      "id": .string(id.id), "title": .string("Existing episode"), "status": .string("Unseen"),
      "saved": .bool(true), "date_listened": .string("2025-06-01"), "tags": .null, "note": .null,
      "updated_at": .string("2025-06-01T00:00:00.000Z"), "hub_at": .null, "deleted_at": .null,
    ]
    fixture.rows = [row]
    let receipt = CoreEnrollmentProfileReceipt(id: profile, revision: fixture.revision)
    let approved = CoreSessionInfo(name: "device", scopes: fixture.scopes,
      replica: .init(allowed: false, reason: nil), enrollmentProfile: receipt)
    let endpoint = try #require(URL(string: "https://example.test"))
    let credential = StoredCredential(endpoint: endpoint, profile: profile, token: fixture.token,
      state: .active, session: approved)
    let store = MemoryCredentialStore()
    try store.save(credential)
    let session = try EnrollmentSession(store: store, factory: { _, _ in fixture })
    let model = MediaCenterModel(enrollment: session, storageRoot: root)
    await model.start()
    #expect(session.state == .connected)
    #expect(session.failure == nil)
    #expect(session.connection?.session.enrollmentProfile == receipt)
    #expect(session.connection.map { Set($0.session.scopes) } == Set(approved.scopes))
    #expect(store.records[credential.id]?.state == .active)
    #expect(fixture.revokes == 0)
    let library = try #require(model.library)
    #expect(library.cards.isEmpty)
    library.section = .library
    await library.refresh()
    #expect(library.matchingItems.map(\.identity) == [id])
    #expect(library.records[id]?.row == row)
    library.opened(id)
    #expect(library.review == nil)
    for role in ["consumedAt", "note", "saved", "status", "tags"] {
      #expect(!library.canEdit(id, role: role))
    }
    #expect(!(await library.setConsumption(id, status: "Done", date: nil)))
    #expect(!(await library.edit(id, role: "note", value: .string("Changed"))))
    #expect((await library.save([id], value: false)).map(\.committed) == [false])
    #expect(library.workspace.drafts.isEmpty)
    #expect(fixture.writeAttempts == 0)
    #expect(fixture.rows == [row])
  }

  @Test(arguments: ["unmapped", "writableAlias", "unknownProfile"])
  func legacyPodcastExceptionCannotAuthorizeExtraWrites(fault: String) async throws {
    let fixture = EnrollmentFixture()
    configureLegacyPodcast(fixture, profile: fault == "unknownProfile" ? "media-center-library" : "media-center-streaming-stills")
    if fault == "unmapped" { fixture.extraScopes.append("tables:patch:podcast_episodes:title") }
    if fault == "writableAlias" { fixture.additionalItems["article"] = fixture.binding }
    let session = try EnrollmentSession(store: MemoryCredentialStore(), factory: { _, token in
      fixture.token = token
      return fixture
    })
    let endpoint = try #require(URL(string: "https://example.test"))
    _ = try session.begin(endpoint: endpoint, name: "Fixture", profile: fixture.profile)
    await session.poll()
    #expect(session.state == .failed)
    #expect(session.failure == "grants: forbidden")
  }

  @Test(arguments: ["book", "podcastEpisode"])
  func libraryOnlyEnrollmentRequiresExactReadsAndRefusesPatchGrants(role: String) async throws {
    let fixture = EnrollmentFixture()
    fixture.itemRole = role
    fixture.profile = "media-center-library"
    if role == "book" { fixture.binding.fields.removeValue(forKey: "saved") }
    let store = MemoryCredentialStore()
    let session = try EnrollmentSession(store: store, factory: { _, token in
      fixture.token = token
      return fixture
    })
    let endpoint = try #require(URL(string: "https://example.test"))
    _ = try session.begin(endpoint: endpoint, name: "Fixture", profile: fixture.profile)
    await session.poll()
    #expect(session.state == .connected)
    #expect(session.connection?.bindings.items[role]?.table == "items")
    await session.disconnect()

    fixture.extraScopes = ["tables:patch:items:status"]
    _ = try session.begin(endpoint: endpoint, name: "Fixture", profile: fixture.profile)
    await session.poll()
    #expect(session.state == .failed)
    #expect(session.failure == "grants: forbidden")

    fixture.extraScopes = []
    fixture.omittedScopes = ["tables:read:items:hub_at"]
    _ = try session.begin(endpoint: endpoint, name: "Fixture", profile: fixture.profile)
    await session.poll()
    #expect(session.state == .failed)
    #expect(session.connection == nil)
  }

  @Test func browserGetsOnlyFingerprintAndCredentialActivatesAfterValidation() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    let approval = try session.begin(
      endpoint: URL(string: "https://example.test")!, name: "Example phone")
    #expect(!approval.url.absoluteString.contains(fixture.token))
    #expect(approval.url.query?.contains("profile=media-center") == true)
    #expect(store.records.values.first?.state == .pending)
    await session.poll()
    #expect(session.connection?.bindings.items["article"]?.table == "items")
    #expect(store.records.values.first?.state == .active)
    await session.disconnect()
    #expect(session.connection == nil)
    #expect(store.records.isEmpty)
    #expect(fixture.revokes == 1)
  }
  @Test func sourceBindingsWithoutStatusesConnect() async throws {
    // The hub's consumer config omits `statuses` on source bindings: sources have no consumption state.
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.source = [
      "id": "id", "title": "title", "follow": "follow", "feedSince": "feed_since",
      "updatedAt": "updated_at", "hubAt": "hub_at", "deletedAt": "deleted_at",
    ]
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    await session.poll()
    #expect(session.state == .connected)
    #expect(session.failure == nil)
    #expect(session.connection?.bindings.sources["youtubeChannel"]?.table == "channels")
    #expect(session.connection?.bindings.sources["youtubeChannel"]?.statuses == [:])
  }
  @Test func aRoleThisClientDoesNotReadStillConnectsButGainsNoEditGrant() async throws {
    // A newer service configuration binds a role ahead of the client that reads it.
    for (grant, failure) in [
      (nil, nil), ("tables:patch:items:saved", nil),
      ("tables:patch:items:future_column", "grants: forbidden"),
    ] as [(String?, String?)] {
      let fixture = EnrollmentFixture()
      fixture.binding.fields["futureRole"] = "future_column"
      fixture.extraScopes = grant.map { [$0] } ?? []
      let session = try EnrollmentSession(
        store: MemoryCredentialStore(),
        factory: { _, token in
          fixture.token = token
          return fixture
        })
      _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
      await session.poll()
      #expect(session.state == (failure == nil ? .connected : .failed), "\(grant ?? "read only")")
      #expect(session.failure == failure)
    }
  }
  @Test func refusedEnrollmentExplainsTheFailingStep() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.extraScopes = ["tables:read:unrelated:id"]
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    await session.poll()
    #expect(session.state == .failed)
    #expect(session.failure == "grants: forbidden")
    #expect(!(session.failure ?? "").contains(fixture.token))
  }
  @Test func cancellingThePollingTaskStillRevokesTheRefusedCredential() async throws {
    // The app polls from `.task(id: state)`, which SwiftUI cancels as soon as the state turns failed.
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.extraScopes = ["tables:read:unrelated:id"]
    fixture.delayRevocation = true
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    let task = Task { await session.poll() }
    while fixture.pendingRevocation == nil { await Task.yield() }
    #expect(session.state == .failed)
    task.cancel()
    fixture.pendingRevocation?.resume(
      returning: .init(status: 200, data: .object(["logged_out": .bool(true)])))
    await task.value
    #expect(store.records.isEmpty)
    #expect(!session.cleanupPending)
  }
  @Test func cancelledPollIsNotARefusal() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.replyError = URLError(.cancelled)
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    await session.poll()
    #expect(session.state == .waiting)
    #expect(fixture.revokes == 0)
    #expect(store.records.values.map(\.state) == [.pending])
  }
  @Test func offlineFileBindingAdmitsTheFilesGrantAndNothingElseDoes() async throws {
    // The offline copy of a video is read through `files:read:youtube/`; the grant
    // belongs to this consumer only when a binding carries the offlineFile role.
    for bound in [true, false] {
      let store = MemoryCredentialStore()
      let fixture = EnrollmentFixture()
      if bound { fixture.binding.fields["offlineFile"] = "offline_file" }
      fixture.extraScopes = ["files:read:youtube/"]
      let session = try EnrollmentSession(
        store: store,
        factory: { _, token in
          fixture.token = token
          return fixture
        })
      _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
      await session.poll()
      #expect((session.state == .connected) == bound)
      #expect((session.connection != nil) == bound)
    }
  }

  @Test func wrongProfileChangedRevisionAndUnboundGrantsFailClosed() async throws {
    for fault in ["profile", "revision", "grant"] {
      let store = MemoryCredentialStore()
      let fixture = EnrollmentFixture()
      if fault == "profile" { fixture.profile = "other" }
      if fault == "revision" { fixture.configRevision = String(repeating: "b", count: 64) }
      if fault == "grant" { fixture.extraScopes = ["tables:read:unrelated:id"] }
      let session = try EnrollmentSession(
        store: store,
        factory: { _, token in
          fixture.token = token
          return fixture
        })
      _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
      await session.poll()
      #expect(session.connection == nil)
      #expect(!store.records.values.contains { $0.state == .active })
      #expect(session.state == .failed)
    }
  }
  @Test func monotonicDeadlineAndPollingBackoffAreEnforced() async throws {
    var now = 0.0
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.status = 401
    let session = try EnrollmentSession(
      store: store, now: { now },
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    await session.poll()
    await session.poll()
    #expect(fixture.replyCount == 1)
    now = 5
    await session.poll()
    #expect(fixture.replyCount == 2)
    now = 301
    await session.poll()
    #expect(session.state == .expired)
    #expect(store.records.values.first?.state == .revoking)
    #expect(session.connection == nil)
    // Never approved: the hub holds nothing to revoke. The candidate stays only for late-approval cleanup.
    #expect(!session.cleanupPending)
    await session.retryCleanup()
    #expect(!session.cleanupPending)
    #expect(store.records.values.first?.state == .revoking)
    fixture.status = 200
    await session.retryCleanup()
    #expect(store.records.isEmpty)
    #expect(!session.cleanupPending)
  }
  @Test func unconfirmedRevocationExplainsItself() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    fixture.revocationStatus = 500
    await session.disconnect()
    #expect(session.cleanupPending)
    #expect(session.cleanupDetail == "revocation: hub did not revoke the device (HTTP 500)")
    fixture.revocationStatus = nil
    await session.retryCleanup()
    #expect(!session.cleanupPending)
    #expect(session.cleanupDetail == nil)
    #expect(store.records.isEmpty)
  }
  @Test func cancellationAndLateApprovalCannotInstallSession() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    fixture.delay = true
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    let task = Task { await session.poll() }
    while fixture.pendingReply == nil { await Task.yield() }
    fixture.status = 401
    await session.disconnect()
    #expect(store.records.values.first?.state == .revoking)
    fixture.status = 200
    fixture.pendingReply?.resume(returning: try fixture.sessionReply())
    await task.value
    #expect(session.connection == nil)
    #expect(store.records.isEmpty)
    #expect(fixture.revokes == 2)
  }
  @Test func expiredAttemptCannotOverwriteAReplacementDuringCleanup() async throws {
    var now = 0.0
    let store = MemoryCredentialStore()
    let first = EnrollmentFixture()
    let next = EnrollmentFixture()
    var useNext = false
    first.delayRevocation = true
    let session = try EnrollmentSession(
      store: store, now: { now },
      factory: { _, token in
        let fixture = useNext ? next : first
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://one.example")!, name: "Example")
    now = 301
    let task = Task { await session.poll() }
    while first.pendingRevocation == nil { await Task.yield() }
    useNext = true
    _ = try session.begin(endpoint: URL(string: "https://two.example")!, name: "Example")
    first.pendingRevocation?.resume(
      returning: .init(status: 200, data: .object(["logged_out": .bool(true)])))
    await task.value
    #expect(session.state == .waiting)
    await session.retryCleanup()
    #expect(next.revokes == 0)
    await session.poll()
    #expect(session.state == .connected)
    #expect(session.connection?.identity.endpoint.host == "two.example")
  }
  @Test func restoreRequiresUnchangedApprovedScopeSetAndRevision() async throws {
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    let first = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try first.begin(endpoint: URL(string: "https://one.example")!, name: "Example")
    await first.poll()
    let active = try #require(store.records.values.first)
    let second = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    try await second.restore(active)
    #expect(second.connection?.identity == first.connection?.identity)
    fixture.revision = String(repeating: "b", count: 64)
    let third = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    await #expect(throws: (any Error).self) { try await third.restore(active) }
    #expect(third.connection == nil)
  }
  @Test func offlineConnectionSnapshotContainsNoCredentialAndCannotCrossAccounts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MemoryCredentialStore()
    let fixture = EnrollmentFixture()
    let session = try EnrollmentSession(
      store: store,
      factory: { _, token in
        fixture.token = token
        return fixture
      })
    _ = try session.begin(endpoint: URL(string: "https://example.test")!, name: "Example")
    await session.poll()
    let connection = try #require(session.connection)
    let credential = try #require(store.records.values.first)
    let snapshots = ConnectionSnapshotStore(directory: root)
    try await snapshots.save(connection)
    #expect(await snapshots.load(credential: credential)?.identity == connection.identity)
    let other = StoredCredential(
      endpoint: credential.endpoint, profile: credential.profile, token: "other-device-token",
      state: .active, session: credential.session)
    #expect(await snapshots.load(credential: other) == nil)
    for file in try FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: nil)
    {
      #expect(try !String(contentsOf: file, encoding: .utf8).contains(fixture.token))
      try Data("broken".utf8).write(to: file)
    }
    #expect(await snapshots.load(credential: credential) == nil)
    #expect(store.records.count == 1)
  }
}
