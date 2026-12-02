import Foundation
import Observation

@Observable @MainActor public final class AvailabilityLibrary {
  public private(set) var regions: [AvailabilityRegion] = []
  public private(set) var providers: [AvailabilityProvider] = []
  public private(set) var message: String?
  private let connection: MediaConnection
  private let workspace: MediaWorkspace
  private var regionRows: [String: CoreRow] = [:]
  private var snapshots: [MediaIdentity: [AvailabilitySnapshot]] = [:]
  private var selectedRegion: String?
  private var regionTicket = UUID()
  private var tickets: [MediaIdentity: UUID] = [:]
  public init(connection: MediaConnection, workspace: MediaWorkspace) {
    self.connection = connection; self.workspace = workspace
  }
  public var configured: Bool { connection.bindings.availability != nil }
  private func string(_ row: CoreRow, _ column: String) -> String? {
    guard case .string(let value) = row[column] else { return nil }; return value
  }
  private func rows(_ binding: RecordBinding, filters: [CoreJSONValue] = [], order: [CoreRowsQueryOrder]? = nil, latest: Bool = false, key: String) async throws -> [CoreRow] {
    guard let deleted = binding.fields["deletedAt"] else { throw HubError.invalidReply }
    var query = RowQuery(table: binding.table, columns: Set(binding.fields.values).sorted(), filter: FeedQueryPlan.all([FeedQueryPlan.predicate(deleted, "is_null", .bool(true))] + filters), order: order, limit: latest ? 1 : 200)
    var result: [CoreRow] = []; var seen = Set<String>()
    for page in 0..<10 {
      let pageKey = "availability:\(key):\(page)"
      await workspace.load(query, key: pageKey)
      guard workspace.connection == connection.identity, let data = workspace.rows[pageKey] else { throw workspace.error ?? HubError.unavailable }
      result.append(contentsOf: data.rows)
      guard !latest, let cursor = data.nextCursor else { return result }
      guard seen.insert(cursor).inserted else { throw HubError.invalidReply }
      query.cursor = cursor
    }
    throw HubError.invalidReply
  }
  public func loadCatalog() async {
    guard let bindings = connection.bindings.availability else { return }
    do {
      let countries = try await rows(bindings.regions, key: "regions")
      let suppliers = try await rows(bindings.providers, key: "providers")
      let rf = bindings.regions.fields, pf = bindings.providers.fields
      let decodedRegions = try countries.map { row -> AvailabilityRegion in
        guard let id = string(row, "id"), id.count == 2, id.utf8.allSatisfy({ (65...90).contains($0) }), let name = string(row, rf["name"]!), !name.isEmpty else { throw HubError.invalidReply }
        return AvailabilityRegion(id: id, name: name)
      }
      let decodedProviders = try suppliers.map { row -> AvailabilityProvider in
        guard let id = string(row, "id"), let name = string(row, pf["name"]!), !name.isEmpty else { throw HubError.invalidReply }
        return AvailabilityProvider(id: id, name: name)
      }
      regions = decodedRegions.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      providers = decodedProviders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      regionRows = Dictionary(uniqueKeysWithValues: countries.compactMap { row in string(row, "id").map { ($0, row) } })
      message = nil
    } catch { message = "Could not load streaming availability. Cached observations may be incomplete." }
  }
  public func requestCountry(_ id: String, now: Date) async -> Bool {
    guard let binding = connection.bindings.availability?.regions, let row = regionRows[id], let requested = binding.fields["requestedAt"], connection.session.scopes.contains("tables:patch:\(binding.table):\(requested)"), let updated = string(row, binding.fields["updatedAt"]!) else { return false }
    let hub = string(row, binding.fields["hubAt"]!)
    let stamp = FeedQueryPlan.timestamp(now)
    let draft = MediaDraft(edit: .init(table: binding.table, id: id, values: [requested: .string(stamp)], expectedRevision: .init(updatedAt: updated, hubAt: hub)))
    do { try await workspace.keep(draft) } catch { message = "Could not preserve the country request."; return false }
    await workspace.submit(draft)
    guard case .committed(let receipt) = workspace.editStates[draft.id] else { message = "Country coverage request was not confirmed. Review Drafts before retrying."; return false }
    regionRows[id]?[requested] = .string(stamp)
    regionRows[id]?[binding.fields["updatedAt"]!] = .string(receipt.revision.updatedAt)
    regionRows[id]?[binding.fields["hubAt"]!] = receipt.revision.hubAt.map(CoreJSONValue.string) ?? .null
    message = nil
    return true
  }
  private func date(_ value: String?) -> Date? {
    guard let value else { return nil }
    let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let parsed = formatter.date(from: value) { return parsed }
    formatter.formatOptions = [.withInternetDateTime]; return formatter.date(from: value)
  }
  public func load(_ identities: Set<MediaIdentity>, region: String?) async {
    if selectedRegion != region { selectedRegion = region; snapshots = [:]; tickets = [:]; regionTicket = UUID() }
    let currentRegion = regionTicket
    guard let region, let bindings = connection.bindings.availability else { return }
    let b = bindings.snapshots, f = b.fields
    let providerMap = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.name) })
    for identity in identities.sorted(by: { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }) where identity.kind == .movie || identity.kind == .tvShow {
      guard regionTicket == currentRegion else { return }
      let current = UUID(); tickets[identity] = current
      do {
        let base = [FeedQueryPlan.predicate(f[identity.kind == .movie ? "movieID" : "showID"]!, "eq", .string(identity.id)), FeedQueryPlan.predicate(f["region"]!, "eq", .string(region))]
        let order = [CoreRowsQueryOrder(column: f["checkedAt"]!, direction: "desc"), CoreRowsQueryOrder(column: "id", direction: "desc")]
        let newest = try await rows(b, filters: base + [FeedQueryPlan.predicate(f["result"]!, "in", .array(["Ready", "Error", "Region Missing"].map(CoreJSONValue.string)))], order: order, latest: true, key: "\(identity.kind.rawValue):\(identity.id):\(region):latest")
        var selected = newest
        if newest.first.flatMap({ string($0, f["result"]!) }) != "Ready" {
          selected += try await rows(b, filters: base + [FeedQueryPlan.predicate(f["result"]!, "eq", .string("Ready"))], order: order, latest: true, key: "\(identity.kind.rawValue):\(identity.id):\(region):ready")
        }
        var decoded: [AvailabilitySnapshot] = []
        for row in selected {
          guard let id = string(row, "id"), let checked = date(string(row, f["checkedAt"]!)), let result = string(row, f["result"]!).flatMap(AvailabilityResult.init(rawValue:)), string(row, f["region"]!) == region else { throw HubError.invalidReply }
          var offers: [AvailabilityOffer] = []
          if result == .ready {
            let ob = bindings.offers, of = ob.fields
            let values = try await rows(ob, filters: [FeedQueryPlan.predicate(of["availabilityID"]!, "eq", .string(id))], key: "\(id):offers")
            offers = try values.map { r in
              guard string(r, of["availabilityID"]!) == id, let provider = string(r, of["providerID"]!), let name = providerMap[provider], let kind = string(r, of["offerType"]!).flatMap(AvailabilityOfferType.init(rawValue:)), case .number(let priority) = r[of["displayPriority"]!], priority.isFinite, priority >= 0, priority < Double(Int.max), priority.rounded() == priority else { throw HubError.invalidReply }
              return AvailabilityOffer(providerID: provider, providerName: name, type: kind, displayPriority: Int(priority))
            }.sorted { ($0.displayPriority, $0.providerID, $0.type.rawValue) < ($1.displayPriority, $1.providerID, $1.type.rawValue) }
          }
          let url = string(row, f["sourceURL"]!).flatMap(URL.init(string:))
          if result == .ready && (url?.scheme != "https" || !["www.themoviedb.org", "themoviedb.org"].contains(url?.host ?? "") || url?.user != nil || url?.password != nil || (url?.port != nil && url?.port != 443)) { throw HubError.invalidReply }
          decoded.append(.init(id: id, media: identity, region: region, checkedAt: checked, result: result, sourceURL: url, offers: offers))
        }
        guard regionTicket == currentRegion, tickets[identity] == current else { continue }
        snapshots[identity] = decoded
      } catch { if regionTicket == currentRegion, tickets[identity] == current { message = "Could not refresh streaming availability. Showing the last known observations." } }
    }
  }
  public func state(for identity: MediaIdentity, region: String?, now: Date) -> AvailabilityState {
    guard workspace.connection == connection.identity, let region, region == selectedRegion else { return AvailabilityPolicy.select([], media: identity, region: region ?? "", now: now) }
    let state = AvailabilityPolicy.select(snapshots[identity] ?? [], media: identity, region: region, now: now)
    return AvailabilityState(snapshot: state.snapshot, stale: state.stale, uncertain: state.uncertain || message != nil)
  }
}
