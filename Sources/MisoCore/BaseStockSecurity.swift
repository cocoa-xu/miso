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
    guard !(try data.contains(OfflineAccount.privacyPolicy)) else {
      throw MisoError.invalid("Unexpected guest privacy override")
    }
    let folders = ["Library", "Users/\(username)/Library"]
    var inspected: [String] = []
    for folder in folders {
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
      return Details(plan: plan, auxiliarySHA256: parent.auxiliary.sha256, inspectedPrivacyDatabases: databases)
    }
  }
}
