import Foundation

@MainActor
public enum BaseStockSecurity {
  public struct Plan: Codable {
    let schemaVersion: Int
    let target: MacOSRelease
    let protectionPolicy: String
    let tartVersion: String
  }

  public struct Details: Encodable {
    let plan: Plan
    let auxiliarySHA256: String
    let inspectedPrivacyDatabases: [String]
    let inheritedRecordingGrantRemoved: Bool
    let screenRecordingPregrantApplied = false
    let sipRuntimeVerified = false
  }

  public static func readPlan(_ url: URL) throws -> Plan? {
    let fields = try JSON.read([String: JSONValue].self, from: url)
    guard fields["protectionPolicy"] != nil else { return nil }
    let plan = try JSONDecoder().decode(Plan.self, from: JSON.encode(fields))
    guard Set(fields.keys) == ["schemaVersion", "target", "protectionPolicy", "tartVersion"],
      plan.schemaVersion == 1, plan.protectionPolicy == "stock-protections-no-screen-recording"
    else { throw MisoError.invalid("Invalid stock Base security plan") }
    _ = try RestoreProfile.select(plan.target)
    try PackageRequest(name: "tart-guest-agent", version: plan.tartVersion).validate()
    return plan
  }

  static func verifyRecordingConsent(_ data: GuestVolume, username: String) throws -> [String] {
    let folders = ["Library", "Users/\(username)/Library"]
    var inspected: [String] = []
    for folder in folders {
      for name in ["SiteOverrides.plist", "MDMOverrides.plist"] {
        let path = folder + "/Application Support/com.apple.TCC/" + name
        guard try data.contains(path) else { continue }
        let policy = try data.plist(path)
        if name == "MDMOverrides.plist", policy.isEmpty { continue }
        guard let services = policy["Services"] as? [String: Any],
          services["ScreenCapture"] == nil
            || (services["ScreenCapture"] as? [Any])?.isEmpty == true
        else { throw MisoError.invalid("Unexpected guest Screen Recording override") }
      }
      let path = folder + "/Application Support/com.apple.TCC/TCC.db"
      guard try data.contains(path) else { continue }
      let database = try SQLiteDatabase(data.path(path), readOnly: true)
      let granted = try database.rows(
        "SELECT 1 FROM access WHERE service = ? AND (auth_value IS NULL OR auth_value NOT IN (0, 1)) LIMIT 1",
        [.text("kTCCServiceScreenCapture")])
      guard granted.isEmpty else { throw MisoError.invalid("Unexpected Screen Recording grant") }
      inspected.append(path)
    }
    return inspected
  }

  static func removeInheritedRecordingGrant(_ data: GuestVolume, target: MacOSRelease) throws -> Bool {
    var removed = false
    if try data.contains(OfflineAccount.privacyPolicy) {
      var policy = try data.plist(OfflineAccount.privacyPolicy)
      guard var services = policy["Services"] as? [String: Any] else {
        throw MisoError.invalid("Unrecognized inherited privacy policy")
      }
      if let capture = services["ScreenCapture"] {
        let expected: [[String: Any]] = [[
          "Allowed": true, "Identifier": "com.apple.screensharing.agent",
          "IdentifierType": "bundleID",
          "CodeRequirement": "identifier \"com.apple.screensharing.agent\" and anchor apple",
        ]]
        guard let entries = capture as? [[String: Any]],
          NSArray(array: entries).isEqual(to: expected)
        else { throw MisoError.invalid("Unrecognized inherited Screen Recording override") }
        services.removeValue(forKey: "ScreenCapture")
        policy["Services"] = services
        let info = try FileMetadata.inspect(data.path(OfflineAccount.privacyPolicy))
        try data.write(
          OfflineAccount.privacyPolicy,
          data: PropertyListSerialization.data(fromPropertyList: policy, format: .binary, options: 0),
          uid: info.st_uid, gid: info.st_gid, mode: info.st_mode & 0o777)
        removed = true
      }
    }
    if try data.contains(OfflineSessionState.databasePath) {
      let path = try data.path(OfflineSessionState.databasePath)
      for suffix in ["-wal", "-shm", "-journal"] {
        guard !(try data.contains(OfflineSessionState.databasePath + suffix)) else {
          throw MisoError.invalid("Inherited TCC database has an active sidecar")
        }
      }
      let database = try SQLiteDatabase(path)
      let condition = "WHERE service='kTCCServiceScreenCapture' AND (auth_value IS NULL OR auth_value NOT IN (0,1))"
      let grants = try database.rows(
        "SELECT client,client_type,auth_value,auth_reason,auth_version,csreq FROM access " + condition)
      if !grants.isEmpty {
        guard let requirement = try OfflineSessionState.screenSharingRequirement(for: target),
          grants == [[.text("com.apple.screensharing.agent"), .integer(0), .integer(2),
            .integer(3), .integer(1), .blob(requirement)]]
        else { throw MisoError.invalid("Unrecognized inherited Screen Recording grant") }
        try database.script("BEGIN IMMEDIATE")
        do {
          try database.rows("DELETE FROM access " + condition)
          guard try database.rows("PRAGMA integrity_check") == [[.text("ok")]] else {
            throw MisoError.invalid("Inherited TCC database integrity failed")
          }
          try database.script("COMMIT")
        } catch {
          try? database.script("ROLLBACK")
          throw error
        }
        removed = true
      }
    }
    return removed
  }

  public static func run(
    source: URL, plan: Plan, boot: URL, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> BaseStageReceipt<Details> {
    let record = try JSON.read(
      ExecutionJournal.Record.self, from: boot.appendingPathComponent("journal.json"))
    guard record.operation == "personalize-boot", record.status == .complete, !record.vmStarted,
      let result = record.result
    else { throw MisoError.invalid("Completed Vanilla boot personalization is required") }
    let parent = try JSONDecoder().decode(BootPersonalization.Receipt.self, from: JSON.encode(result))
    guard parent.profile.release == plan.target else { throw MisoError.invalid("Stock boot target mismatch") }
    _ = try Artifacts.resolve(parent.auxiliary, under: boot, cancellation: cancellation)
    return try BaseImageStage.run(
      source: source, output: output, operation: "base-security", cancellation: cancellation
    ) { bundle, target, journal in
      guard target == plan.target,
        try SafeFile.sha256(bundle.appendingPathComponent("aux.bin")) == parent.auxiliary.sha256
      else { throw MisoError.invalid("Base auxiliary storage differs from Vanilla") }
      let preparation = try DiskImageSession(
        image: bundle.appendingPathComponent("disk.img"), readOnly: false, journal: journal)
      let removed = try preparation.withAttachment { session in
        let main = try BaseImageStage.mainContainer(session)
        let data = try ImageMounts.mount(
          main.volume(role: "Data"), session: session, journal: journal,
          name: "consent-data", readOnly: false)
        _ = try BaseImageStage.Account(username, data: data)
        return try removeInheritedRecordingGrant(data, target: target)
      }
      let session = try DiskImageSession(
        image: bundle.appendingPathComponent("disk.img"), readOnly: true, journal: journal)
      let databases = try session.withAttachment { session in
        let main = try BaseImageStage.mainContainer(session)
        let data = try ImageMounts.mount(
          main.volume(role: "Data"), session: session, journal: journal,
          name: "stock-data", readOnly: true)
        _ = try BaseImageStage.Account(username, data: data)
        return try verifyRecordingConsent(data, username: username)
      }
      return Details(
        plan: plan, auxiliarySHA256: parent.auxiliary.sha256,
        inspectedPrivacyDatabases: databases, inheritedRecordingGrantRemoved: removed)
    }
  }
}
