import Foundation

struct ArrivalCheckpoint: Codable, Equatable, Sendable {
  let query: String
  var filter: CoreJSONValue?
  var mark: TableMark
  let baseline: Date
  /// A paginated query's cursor is tied to this original sort boundary.
  let boundary: CoreRow?
}

func arrival(_ row: CoreRow) -> String? {
  guard case .string(let stamp) = row["hub_at"],
    stamp.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#, options: .regularExpression) != nil
  else { return nil }
  return stamp
}

extension CachedMediaPage {
  func merging(
    arrivals: RowPage?, releases: RowPage?, query: RowQuery, mark: TableMark,
    checkpoint: ArrivalCheckpoint
  ) throws -> Self? {
    if let arrivals {
      guard arrivals.nextCursor == nil, arrivals.rows.count < 100,
        arrivals.rows.filter({ arrival($0) == mark.value }).count == mark.count
      else { return nil }
    }
    guard releases?.nextCursor == nil else { return nil }
    let columns = Set(query.columns)
    var changed: [String: CoreRow] = [:]
    for row in arrivals?.rows ?? [] {
      guard Set(row.keys) == columns, case .string(let id) = row["id"], !id.isEmpty,
        changed[id] == nil, let stamp = arrival(row),
        stamp >= checkpoint.mark.value, stamp <= mark.value
      else { return nil }
      changed[id] = row
    }

    for row in releases?.rows ?? [] {
      guard Set(row.keys) == columns, case .string(let id) = row["id"], !id.isEmpty,
        row["hub_at"] == .null || arrival(row).map({ $0 <= mark.value }) == true,
        changed[id].map({ $0 == row }) ?? true
      else { return nil }
      changed[id] = row
    }

    let order = (query.order ?? []) + ((query.order ?? []).contains { $0.column == "id" }
      ? [] : [.init(column: "id", direction: "asc")])
    var merged: [CoreRow] = []
    for row in rows {
      guard case .string(let id) = row["id"] else { return nil }
      if changed[id] == nil {
        // An inclusive reply should include every retained row on this boundary.
        guard arrivals == nil || arrival(row) != checkpoint.mark.value else { return nil }
        merged.append(row)
      }
    }
    for row in changed.values {
      if let filter = query.filter, try !matches(filter, row: row) { continue }
      if let boundary = checkpoint.boundary, try precedes(boundary, row, order: order) { continue }
      merged.append(row)
    }
    // Cap the cache and retain the original query's opaque paging cursor. If a
    // complete page now needs a cursor, only the server can make it.
    guard merged.count <= (nextCursor == nil ? query.limit ?? 50 : 100) else { return nil }
    var page = self
    page.rows = try merged.sorted { try precedes($0, $1, order: order) }
    page.checkpoint?.mark = mark
    page.checkpoint?.filter = query.filter
    return page
  }
}

/// A followed source's upper release bound advances independently of the
/// arrival mark. Return only the newly eligible interval under the same filters.
func newlyReleasedFilter(
  from old: CoreJSONValue?, to new: CoreJSONValue?, releaseColumn: String?
) throws -> CoreJSONValue? {
  if old == new { return nil }
  guard let releaseColumn,
    case .object(let before) = old, case .object(let after) = new
  else { throw HubError.invalidReply }
  for group in ["and", "or"] {
    guard case .array(let previous) = before[group], case .array(let current) = after[group],
      previous.count == current.count else { continue }
    let additions = try zip(previous, current).map {
      try newlyReleasedFilter(from: $0, to: $1, releaseColumn: releaseColumn)
    }
    if group == "or" { return FeedQueryPlan.any(additions.compactMap { $0 }) }
    // Feed plans have one widening branch per conjunction. Keep its siblings.
    let changed = additions.indices.filter { additions[$0] != nil }
    guard changed.count == 1, let index = changed.first, let interval = additions[index]
    else { throw HubError.invalidReply }
    var filters = current
    filters[index] = interval
    return FeedQueryPlan.all(filters)
  }
  guard before["column"] == .string(releaseColumn), after["column"] == before["column"],
    before["op"] == .string("lte"), after["op"] == before["op"],
    case .string(let lower) = before["value"], case .string(let upper) = after["value"],
    lower.count == upper.count, lower < upper
  else { throw HubError.invalidReply }
  return FeedQueryPlan.all([
    FeedQueryPlan.predicate(releaseColumn, "gte", .string(lower)),
    FeedQueryPlan.predicate(releaseColumn, "lte", .string(upper)),
  ])
}

private func matches(_ filter: CoreJSONValue, row: CoreRow) throws -> Bool {
  guard case .object(let filter) = filter else { throw HubError.invalidReply }
  if case .array(let children) = filter["and"] {
    return try children.allSatisfy { try matches($0, row: row) }
  }
  if case .array(let children) = filter["or"] {
    return try children.contains { try matches($0, row: row) }
  }
  guard case .string(let column) = filter["column"], case .string(let op) = filter["op"],
    let actual = row[column], let expected = filter["value"]
  else { throw HubError.invalidReply }
  switch op {
  case "is_null": return expected == .bool(actual == .null)
  case "eq": return try equal(actual, expected)
  case "in":
    guard case .array(let values) = expected else { throw HubError.invalidReply }
    return try values.contains { try equal(actual, $0) }
  case "gte", "lte":
    guard actual != .null else { return false }
    let rank = try compare(actual, expected)
    return op == "gte" ? rank != .orderedAscending : rank != .orderedDescending
  default: throw HubError.invalidReply
  }
}

private func equal(_ lhs: CoreJSONValue, _ rhs: CoreJSONValue) throws -> Bool {
  if lhs == .null || rhs == .null { return lhs == rhs }
  return try compare(lhs, rhs) == .orderedSame
}

private func precedes(_ lhs: CoreRow, _ rhs: CoreRow, order: [CoreRowsQueryOrder]) throws -> Bool {
  for sort in order {
    guard let a = lhs[sort.column], let b = rhs[sort.column] else { throw HubError.invalidReply }
    if a == .null || b == .null {
      if a != b { return b == .null } // Soma sorts NULL last in both directions.
      continue
    }
    let rank = try compare(a, b)
    if rank != .orderedSame { return rank == (sort.direction == "asc" ? .orderedAscending : .orderedDescending) }
  }
  return false
}

private func compare(_ lhs: CoreJSONValue, _ rhs: CoreJSONValue) throws -> ComparisonResult {
  func number(_ value: CoreJSONValue) -> Double? {
    switch value {
    case .number(let value): return value
    case .bool(let value): return value ? 1 : 0 // SQLite stores bool as an integer.
    default: return nil
    }
  }
  if let a = number(lhs), let b = number(rhs) {
    return a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
  }
  if case .string(let a) = lhs, case .string(let b) = rhs {
    if a.utf8.elementsEqual(b.utf8) { return .orderedSame }
    return a.utf8.lexicographicallyPrecedes(b.utf8) ? .orderedAscending : .orderedDescending
  }
  // Leave coercion and unsupported types to the service's original query.
  throw HubError.invalidReply
}
