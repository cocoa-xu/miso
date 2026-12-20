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
