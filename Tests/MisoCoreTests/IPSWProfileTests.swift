import Foundation
import Testing

@testable import MisoCore

@Test(arguments: [
  ("27.0.1", "26A434", 452_985_088, 54_539_840),
  ("27.3", "26C5035r", 453_181_440, 54_687_090),
  ("27.4", "26D5036g", 453_246_976, 54_752_647),
])
func profileInspectionCalculatesExistingVersionStamps(
  version: String, build: String, expectedVersion: Int, expectedBuild: Int
) throws {
  let stamps = try IPSWProfile.versionStamps(.init(version: version, build: build))
  #expect(stamps.version == expectedVersion)
  #expect(stamps.build == expectedBuild)
}

@Test(arguments: ["26D5036G", "26D5036g\n", "26DD5036g", "26D-1", "unknown"])
func profileInspectionRejectsMalformedBuilds(_ build: String) {
  #expect(throws: MisoError.self) {
    try IPSWProfile.versionStamps(.init(version: "27.4", build: build))
  }
}

@Test func profileInspectionAcceptsUnknownBuildsAndRejectsConflictingMetadata() throws {
  let target = MacOSRelease(version: "27.5", build: "26E5000a")
  let identity: [String: Any] = [
    "Ap,ProductType": "VirtualMac2,1", "ProductMarketingVersion": target.version,
    "Info": [
      "DeviceClass": "vma2macosap", "Variant": "Customer Erase Install (IPSW)",
      "BuildNumber": target.build, "RestoreBehavior": "Erase", "ContentEncoding": "aea",
    ],
    "Manifest": ["OS": ["Info": ["Path": "system.dmg.aea"]]],
  ]
  let restore: [String: Any] = [
    "ProductVersion": target.version, "ProductBuildVersion": target.build,
    "SupportedProductTypes": ["VirtualMac2,1"],
  ]
  var manifest = restore
  manifest["ManifestVersion"] = 0
  manifest["BuildIdentities"] = [identity]
  let selected = try IPSWProfile.select(manifest: manifest, restore: restore)
  #expect(selected.0 == target && selected.1 == "system.dmg.aea")
  #expect(throws: MisoError.self) { try RestoreProfile.select(target) }
  manifest["BuildIdentities"] = [identity, identity]
  #expect(throws: MisoError.self) { try IPSWProfile.select(manifest: manifest, restore: restore) }
  manifest["BuildIdentities"] = [identity]
  manifest["ProductBuildVersion"] = "26E5000b"
  #expect(throws: MisoError.self) { try IPSWProfile.select(manifest: manifest, restore: restore) }
}

@Test func profileInspectionDiscoversSchemaVersionsAndRejectsAmbiguity() throws {
  let schema = """
    CREATE TABLE IF NOT EXISTS admin (key TEXT PRIMARY KEY, value INTEGER);
    INSERT INTO admin VALUES ('version', 38);
    CREATE TABLE IF NOT EXISTS access (service TEXT);
    """
  let binary = Data(("prefix\0" + schema + "\0suffix").utf8)
  let result = try IPSWProfile.tccSchema(in: binary)
  #expect(result.version == 38)
  #expect(result.sha256 == SafeFile.sha256(Data(schema.utf8)))
  #expect(throws: MisoError.self) { try IPSWProfile.tccSchema(in: Data("missing".utf8)) }
  let other = schema.replacingOccurrences(of: "38", with: "39")
  #expect(throws: MisoError.self) {
    try IPSWProfile.tccSchema(in: binary + Data(("\0" + other + "\0").utf8))
  }
}

@Test func yamlImageProfileRoundTripsAnUnregisteredBuild() throws {
  let target = MacOSRelease(version: "27.5", build: "26E5000a")
  let stamps = try IPSWProfile.versionStamps(target)
  let digest = String(repeating: "a", count: 64)
  let report = IPSWProfile.Report(
    target: target, ipswSHA256: digest, loginSHA256: digest, tccdSHA256: digest,
    replaydSHA256: digest, schemaSHA256: digest, schemaVersion: 38,
    versionNumber: stamps.version, buildNumber: stamps.build)
  let profile = try ImageProfile.generated(from: report)
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let path = temporary.url.appendingPathComponent("profile.yaml")
  try profile.write(to: path)
  #expect(try ImageProfile.read(path) == profile)
  #expect(profile.restore.release == target)
  #expect(profile.session?.schemaVersion == 38)
  #expect(profile.captureReminderSHA256 == digest)
  #expect(throws: (any Error).self) { try profile.write(to: path) }
  let malformed = temporary.url.appendingPathComponent("invalid.yaml")
  let text = try String(contentsOf: path, encoding: .utf8)
  try Data(text.replacingOccurrences(of: digest, with: "invalid").utf8).write(to: malformed)
  #expect(throws: (any Error).self) { try ImageProfile.read(malformed) }
}

@Test func goldenGate274YamlProfileBindsSessionAndCaptureImplementations() throws {
  let target = MacOSRelease(version: "27.4", build: "26D5036g")
  let session = try #require(try OfflineSessionState.profile(for: target))
  let profile = try #require(ImageProfile.find(target))
  let digest = try #require(profile.captureReminderSHA256)
  let expiry = Date(timeIntervalSince1970: 4_102_444_800)
  let policy = BaseCaptureReminder.Policy(
    schemaVersion: 1, replaydSHA256: digest, expiresAt: expiry)
  try policy.validate(target: target)
  #expect(session.versionNumber == 453_246_976 && session.buildNumber == 54_752_647)
  #expect(throws: MisoError.self) {
    try policy.validate(target: .init(version: "27.4", build: "26D5036h"))
  }
  #expect(throws: MisoError.self) {
    try BaseCaptureReminder.Policy(
      schemaVersion: 1, replaydSHA256: String(repeating: "0", count: 64), expiresAt: expiry
    ).validate(target: target)
  }
}
