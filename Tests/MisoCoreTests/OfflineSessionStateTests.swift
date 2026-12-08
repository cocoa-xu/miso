import Foundation
import Testing

@testable import MisoCore

private let sessionTarget = MacOSRelease(version: "27.0", build: "26A428")
private let sessionSchema = """
  CREATE TABLE IF NOT EXISTS admin (key TEXT PRIMARY KEY, value INTEGER);
  INSERT INTO admin VALUES ('version', 36);
  CREATE TABLE IF NOT EXISTS access (
    service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, auth_reason INTEGER,
    auth_version INTEGER, csreq BLOB, flags INTEGER, one_time_reprompt_eligible INTEGER,
    indirect_object_identifier_type INTEGER, indirect_object_identifier TEXT DEFAULT 'UNUSED',
    PRIMARY KEY(service,client,client_type,indirect_object_identifier));
  """

@Test func goldenGatePatchSessionUsesExactImplementationAndVersionStamps() throws {
  let target = MacOSRelease(version: "27.0.1", build: "26A434")
  let profile = try #require(try OfflineSessionState.profile(for: target))
  let previous = try #require(try OfflineSessionState.profile(for: sessionTarget))
  #expect(profile.stamps["SystemVersionStampAsString"] as? String == "27.0.1")
  #expect(profile.stamps["BuildVersionStampAsString"] as? String == "26A434")
  #expect(profile.versionNumber == (27 << 24) | (1 << 8))
  #expect(profile.buildNumber == (26 << 21) | (434 << 5))
  #expect(profile.loginSHA256 != previous.loginSHA256)
  #expect(profile.loginSHA256 == "59aed05e3e14eaaf551aa4cc488205a72867f385c36620f991849687ac68058d")
  #expect(profile.tccdSHA256 == previous.tccdSHA256)
  #expect(profile.schemaSHA256 == previous.schemaSHA256)
  #expect(
    try OfflineSessionState.screenSharingRequirement(for: target)
      == OfflineSessionState.screenSharingRequirement(for: sessionTarget))
  for release in [
    MacOSRelease(version: "27.0.1", build: "26A428"),
    .init(version: "27.0", build: "26A434"), .init(version: "27.0.2", build: "26A434"),
  ] {
    #expect(throws: (any Error).self) { try OfflineSessionState.profile(for: release) }
  }
}

@Test func sessionProfilesBindOnlyReviewedReleasesAndCodeIdentity() throws {
  let profile = try #require(try OfflineSessionState.profile(for: sessionTarget))
  #expect(profile.stamps["SystemVersionStampAsString"] as? String == "27.0")
  #expect(profile.stamps["BuildVersionStampAsString"] as? String == "26A428")
  #expect(profile.stamps["SystemVersionStampAsNumber"] as? Int == 452_984_832)
  #expect(profile.stamps["BuildVersionStampAsNumber"] as? Int == 54_539_648)
  let requirement = try #require(
    try OfflineSessionState.screenSharingRequirement(for: sessionTarget))
  #expect(requirement.count == 60)
  for target in [
    MacOSRelease(version: "15.6.1", build: "24G90"), .init(version: "26.6.2", build: "25G83"),
  ] {
    #expect(try OfflineSessionState.profile(for: target) == nil)
    #expect(try OfflineSessionState.screenSharingRequirement(for: target) == nil)
  }
  #expect(throws: (any Error).self) {
    try OfflineSessionState.profile(for: .init(version: "27.0", build: "26A999"))
  }
}

@Test func sessionCaptureGrantSurvivesBaseSeedingAndIsIdempotent() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let path = temporary.url.appendingPathComponent("TCC.db")
  let requirement = try #require(
    try OfflineSessionState.screenSharingRequirement(for: sessionTarget))
  try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  let grants = try BaseTCC.grants(
    agent: "opt/homebrew/Cellar/tart-guest-agent/0.15.0/bin/tart-guest-agent")
  #expect(
    try BaseTCC.seed(
      path, schema: sessionSchema, version: 36, grants: grants, preservedRequirement: requirement)
      == 15)
  let before = try SQLiteDatabase(path, readOnly: true).rows(
    "SELECT * FROM access ORDER BY service,client")
  try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  #expect(
    try SQLiteDatabase(path, readOnly: true).rows("SELECT * FROM access ORDER BY service,client")
      == before)
}

@Test func sessionCaptureMergePreservesExistingBaseGrants() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let path = temporary.url.appendingPathComponent("TCC.db")
  let grants = try BaseTCC.grants(
    agent: "opt/homebrew/Cellar/tart-guest-agent/0.15.0/bin/tart-guest-agent")
  #expect(try BaseTCC.seed(path, schema: sessionSchema, version: 36, grants: grants) == 14)
  let query =
    "SELECT * FROM access WHERE client!='com.apple.screensharing.agent' ORDER BY service,client"
  let before = try SQLiteDatabase(path, readOnly: true).rows(query)
  let requirement = try #require(
    try OfflineSessionState.screenSharingRequirement(for: sessionTarget))
  try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  #expect(try SQLiteDatabase(path, readOnly: true).rows(query) == before)
  #expect(
    try SQLiteDatabase(path, readOnly: true).rows("SELECT count(*) FROM access") == [[.integer(15)]]
  )
}

@Test func sessionCaptureMergeRejectsChangedIdentityAndActiveSidecars() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let path = temporary.url.appendingPathComponent("TCC.db")
  let requirement = try #require(
    try OfflineSessionState.screenSharingRequirement(for: sessionTarget))
  try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  try SQLiteDatabase(path).rows("UPDATE access SET auth_value=1")
  let before = try SafeFile.sha256(path)
  #expect(throws: (any Error).self) {
    try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  }
  #expect(try SafeFile.sha256(path) == before)
  try SafeFile.writeNew(Data(), to: URL(fileURLWithPath: path.path + "-wal"))
  #expect(throws: (any Error).self) {
    try OfflineSessionState.seed(path, schema: sessionSchema, version: 36, requirement: requirement)
  }
}

@Test(arguments: [("27.2", "26B118", 0, 118), ("27.2", "26B123", 0, 123), ("27.2.1", "26B131", 1, 131)])
func goldenGate272SessionUsesItsOwnSchemaAndVersionStamps(
  version: String, build: String, patch: Int, sequence: Int
) throws {
  let target = MacOSRelease(version: version, build: build)
  let profile = try #require(try OfflineSessionState.profile(for: target))
  let previous = try #require(try OfflineSessionState.profile(for: sessionTarget))
  let other = try #require(
    try OfflineSessionState.profile(
      for: .init(version: "27.2", build: build == "26B118" ? "26B123" : "26B118")))
  #expect(profile.loginSHA256 != other.loginSHA256)
  #expect(profile.versionNumber == (27 << 24) | (2 << 16) | (patch << 8))
  #expect(profile.buildNumber == (26 << 21) | (1 << 16) | (sequence << 5))
  #expect(profile.schemaVersion == 37)
  #expect(profile.tccdSHA256 != previous.tccdSHA256)
  #expect(profile.schemaSHA256 != previous.schemaSHA256)
  for release in [
    MacOSRelease(version: "27.2", build: "26A434"),
    .init(version: "27.0.1", build: "26B118"), .init(version: "27.2", build: "26B119"),
    .init(version: "27.2", build: "26B131"), .init(version: "27.2.1", build: "26B123"),
    .init(version: "27.2.1", build: "26B132"),
  ] {
    #expect(throws: (any Error).self) { try OfflineSessionState.profile(for: release) }
  }
}

@Test func goldenGate273SessionUsesBetaBuildStampAndRejectsUnreviewedBuilds() throws {
  let target = MacOSRelease(version: "27.3", build: "26C5035r")
  let profile = try #require(try OfflineSessionState.profile(for: target))
  #expect(profile.versionNumber == (27 << 24) | (3 << 16))
  #expect(profile.buildNumber == (26 << 21) | (2 << 16) | (5035 << 5) | 18)
  #expect(profile.schemaVersion == 37)
  for release in [
    MacOSRelease(version: "27.3", build: "26C5035"),
    .init(version: "27.3", build: "26C5035s"), .init(version: "27.2", build: "26C5035r"),
  ] {
    #expect(throws: (any Error).self) { try OfflineSessionState.profile(for: release) }
  }
}

@Test func goldenGate273RCSessionUsesReleaseBuildStamp() throws {
  let profile = try #require(
    try OfflineSessionState.profile(for: .init(version: "27.3", build: "26C60")))
  #expect(profile.versionNumber == (27 << 24) | (3 << 16))
  #expect(profile.buildNumber == (26 << 21) | (2 << 16) | (60 << 5))
  #expect(profile.schemaVersion == 37)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MISO_SESSION_SYSTEM"] != nil))
func nativeSessionSchemaPreservesScreenSharingThroughBaseSeeding() throws {
  let system = URL(
    fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MISO_SESSION_SYSTEM"]))
  let version = try RestoreInspection.plist(
    SafeFile.read(
      system.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist"),
      limit: 1 << 20))
  let target = MacOSRelease(
    version: try #require(version["ProductVersion"] as? String),
    build: try #require(version["ProductBuildVersion"] as? String))
  let profile = try #require(try OfflineSessionState.profile(for: target))
  for (path, hash) in [
    (OfflineSessionState.loginPath, profile.loginSHA256),
    (OfflineSessionState.tccdPath, profile.tccdSHA256),
  ] {
    let file = system.appendingPathComponent(path)
    try AppleCode.validate(file, scope: .executable)
    #expect(try SafeFile.sha256(file) == hash)
  }
  let schema = try BaseTCC.schema(
    in: SafeFile.read(system.appendingPathComponent(OfflineSessionState.tccdPath), limit: 64 << 20),
    version: profile.schemaVersion, sha256: profile.schemaSHA256)
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let path = temporary.url.appendingPathComponent("TCC.db")
  let requirement = try #require(try OfflineSessionState.screenSharingRequirement(for: target))
  try OfflineSessionState.seed(
    path, schema: schema, version: profile.schemaVersion, requirement: requirement)
  let query = "SELECT * FROM access WHERE client='com.apple.screensharing.agent'"
  let before = try SQLiteDatabase(path, readOnly: true).rows(query)
  let grants = try BaseTCC.grants(
    agent: "opt/homebrew/Cellar/tart-guest-agent/0.15.0/bin/tart-guest-agent")
  #expect(
    try BaseTCC.seed(
      path, schema: schema, version: profile.schemaVersion, grants: grants,
      preservedRequirement: requirement) == 15)
  try OfflineSessionState.seed(
    path, schema: schema, version: profile.schemaVersion, requirement: requirement)
  let database = try SQLiteDatabase(path, readOnly: true)
  #expect(try database.rows(query) == before)
  #expect(try database.rows("PRAGMA integrity_check") == [[.text("ok")]])
}
