import Foundation
import Testing

@testable import MisoCore

@MainActor
@Test(arguments: [
  MacOSRelease(version: "27.3", build: "26C60"),
  MacOSRelease(version: "27.4", build: "26D5036g"),
])
func stockBasePlanRequiresAnExplicitPolicy(_ release: MacOSRelease) throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let url = temp.url.appendingPathComponent("plan.json")
  let target = ["version": release.version, "build": release.build]
  var fields: [String: Any] = ["schemaVersion": 1, "target": target, "tartVersion": "0.16.0"]
  try JSONSerialization.data(withJSONObject: fields).write(to: url)
  #expect(try BaseStockSecurity.readPlan(url) == nil)
  fields["protectionPolicy"] = "stock-protections-no-screen-recording"
  try JSONSerialization.data(withJSONObject: fields).write(to: url)
  #expect(try BaseStockSecurity.readPlan(url)?.target == release)
  fields["unexpectedOverride"] = true
  try JSONSerialization.data(withJSONObject: fields).write(to: url)
  #expect(throws: (any Error).self) { try BaseStockSecurity.readPlan(url) }
}

@MainActor
@Test func stockBaseRemovesOnlyTheInheritedRecordingGrant() throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let data = try GuestVolume(temp.url)
  let target = MacOSRelease(version: "27.4", build: "26D5036g")
  let entry: [String: Any] = [
    "Allowed": true, "Identifier": "com.apple.screensharing.agent",
    "IdentifierType": "bundleID",
    "CodeRequirement": "identifier \"com.apple.screensharing.agent\" and anchor apple",
  ]
  let policy = ["Services": ["ScreenCapture": [entry], "PostEvent": [entry]]]
  let policyURL = try data.path(OfflineAccount.privacyPolicy, createParents: true)
  try PropertyListSerialization.data(fromPropertyList: policy, format: .binary, options: 0)
    .write(to: policyURL)
  let database = try SQLiteDatabase(data.path(OfflineSessionState.databasePath))
  try database.script("CREATE TABLE access(service TEXT,client TEXT,client_type INTEGER,auth_value INTEGER,auth_reason INTEGER,auth_version INTEGER,csreq BLOB)")
  let requirement = try #require(try OfflineSessionState.screenSharingRequirement(for: target))
  try database.rows("INSERT INTO access VALUES('kTCCServiceScreenCapture','com.apple.screensharing.agent',0,2,3,1,?)", [.blob(requirement)])
  try database.script("INSERT INTO access VALUES('kTCCServicePostEvent','other',0,2,3,1,NULL)")
  #expect(try BaseStockSecurity.removeInheritedRecordingGrant(data, target: target))
  #expect(try BaseStockSecurity.verifyRecordingConsent(data, username: "admin") == [OfflineSessionState.databasePath])
  let services = try #require(try data.plist(OfflineAccount.privacyPolicy)["Services"] as? [String: Any])
  #expect(services["ScreenCapture"] == nil)
  #expect(NSArray(array: try #require(services["PostEvent"] as? [[String: Any]])).isEqual(to: [entry]))
  #expect(try database.rows("SELECT service,client FROM access") == [[.text("kTCCServicePostEvent"), .text("other")]])
  #expect(try !BaseStockSecurity.removeInheritedRecordingGrant(data, target: target))
  try database.script("INSERT INTO access VALUES('kTCCServiceScreenCapture','unexpected',0,2,3,1,NULL)")
  #expect(throws: (any Error).self) { try BaseStockSecurity.removeInheritedRecordingGrant(data, target: target) }
}

@MainActor
@Test func stockBaseRejectsUnknownRecordingPolicies() throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let data = try GuestVolume(temp.url)
  let target = MacOSRelease(version: "27.4", build: "26D5036g")
  let path = try data.path(OfflineAccount.privacyPolicy, createParents: true)
  let policies: [Any] = [true, [["Allowed": true, "Identifier": "other"]]]
  for capture in policies {
    try PropertyListSerialization.data(
      fromPropertyList: ["Services": ["ScreenCapture": capture]], format: .binary, options: 0).write(to: path)
    #expect(throws: (any Error).self) { try BaseStockSecurity.removeInheritedRecordingGrant(data, target: target) }
    #expect(throws: (any Error).self) { try BaseStockSecurity.verifyRecordingConsent(data, username: "admin") }
  }
}

@MainActor
@Test func stockBaseAuditRejectsExplicitScreenRecordingGrantsAndOverrides() throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let data = try GuestVolume(temp.url)
  #expect(try BaseStockSecurity.verifyRecordingConsent(data, username: "admin").isEmpty)
  let path = "Users/admin/Library/Application Support/com.apple.TCC/TCC.db"
  let url = try data.path(path, createParents: true)
  let database = try SQLiteDatabase(url)
  try database.script("CREATE TABLE access(service TEXT, auth_value INTEGER)")
  try database.script("INSERT INTO access VALUES('kTCCServiceScreenCapture', 0)")
  #expect(try BaseStockSecurity.verifyRecordingConsent(data, username: "admin") == [path])
  try database.script("UPDATE access SET auth_value = 2")
  #expect(throws: (any Error).self) { try BaseStockSecurity.verifyRecordingConsent(data, username: "admin") }
  try database.script("DELETE FROM access")
  try Data().write(to: data.path(OfflineAccount.privacyPolicy, createParents: true))
  #expect(throws: (any Error).self) { try BaseStockSecurity.verifyRecordingConsent(data, username: "admin") }
}
