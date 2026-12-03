import Foundation
import Testing

@testable import MediaKit

@Test @MainActor func canonicalEnrollmentFixturesRunInJavaScriptCore() throws {
  let policy = try EnrollmentPolicy()
  let fixtures = try #require(
    Bundle.module.url(forResource: "enrollment-policy", withExtension: "json"))
  let root = try #require(
    JSONSerialization.jsonObject(with: Data(contentsOf: fixtures)) as? [String: Any])
  let cases = try #require(root["cases"] as? [[String: Any]])
  #expect(cases.count > 10)
  for fixture in cases {
    let operation = try #require(fixture["operation"] as? String)
    let args = try JSONSerialization.data(withJSONObject: fixture["args"]!)
    if fixture["error"] != nil {
      #expect(throws: (any Error).self, Comment(rawValue: fixture["name"] as! String)) {
        try policy.call(operation, arguments: args)
      }
    } else {
      let actual = try policy.call(operation, arguments: args)
      let want = try JSONSerialization.data(
        withJSONObject: fixture["want"]!, options: [.sortedKeys, .fragmentsAllowed])
      let normalized = try JSONSerialization.data(
        withJSONObject: JSONSerialization.jsonObject(with: actual, options: .fragmentsAllowed),
        options: [.sortedKeys, .fragmentsAllowed])
      #expect(normalized == want, Comment(rawValue: fixture["name"] as! String))
    }
  }
}

@Test @MainActor func canonicalCaptureReceiptsRequireVerifiedIdentity() throws {
  let policy = try EnrollmentPolicy()
  let id = "11111111-1111-4111-8111-111111111111"
  let accepted = Data(
    "{\"value\":{\"request_id\":\"\(id)\",\"state\":\"received\"},\"requestId\":\"\(id)\"}".utf8)
  let receipt = try JSONDecoder().decode(
    CoreCaptureReceipt.self, from: policy.call("validateCaptureReceipt", arguments: accepted))
  #expect(receipt.state == "received")
  #expect(receipt.item == nil)
  #expect(throws: (any Error).self) {
    try policy.call(
      "validateCaptureReceipt",
      arguments: Data(
        "{\"value\":{\"request_id\":\"\(id)\",\"state\":\"saved\"},\"requestId\":\"\(id)\"}".utf8))
  }
}


@Test @MainActor func enrollmentScopeCeilingPreservesExactAuthority() throws {
  let policy = try EnrollmentPolicy()
  for count in [256, 277, 512, 513] {
    let scopes = (0..<count).map { "tables:read:items:" + ($0 == 0 ? "id" : "field_\($0)") }
    func validate(_ grants: [String]) throws {
      let session: [String: Any] = [
        "name": "device:" + String(repeating: "a", count: 64), "scopes": grants,
        "enrollmentProfile": ["id": "library", "revision": String(repeating: "b", count: 64)],
        "capabilities": ["row_api": "v1", "schema": "none", "replica_sync": false],
      ]
      let arguments = try JSONSerialization.data(withJSONObject: [
        "data": session, "expectedProfile": ["id": "library", "scopes": grants],
      ])
      _ = try policy.call("validateDeviceSession", arguments: arguments)
    }
    if count <= 512 {
      try validate(scopes)
    } else {
      #expect(throws: (any Error).self) { try validate(scopes) }
    }
    for invalid in ["full", "admin", "tables:patch:items:field_1", "catalog:read:other:field_1", scopes[0]] {
      #expect(throws: (any Error).self) { try validate(Array(scopes.dropLast()) + [invalid]) }
    }
  }
}
