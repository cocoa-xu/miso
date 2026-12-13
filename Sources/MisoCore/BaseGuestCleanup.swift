import Darwin
import Foundation

public enum BaseGuestCleanup {
  struct CertificateEvidence: Decodable {
    let details: BaseCertificates.Details
    let bootSession: String
    let defaultPythonFingerprintsVerified: Bool
    let baseComplete: Bool
  }

  public static func plan(
    recipe url: URL, inputs: URL, certificateJournal: URL, certificateJournalSHA256: String,
    output: URL, cancellation: CancellationToken? = nil
  ) throws -> BaseCleanup.Plan {
    let recipe = try JSON.read(BaseBuildRecipe.self, from: url)
    try recipe.validate()
    try SafeFile.validateSHA256(certificateJournalSHA256)
    let bytes = try SafeFile.read(certificateJournal, limit: 16 << 20)
    guard SafeFile.sha256(bytes) == certificateJournalSHA256 else {
      throw MisoError.invalid("The native certificate journal SHA-256 differs")
    }
    let record = try JSON.decode(ExecutionJournal.Record.self, from: bytes)
    guard record.schemaVersion == 1, record.operation == "guest-base-certificates",
      record.status == .complete, let result = record.result
    else {
      throw MisoError.invalid("A completed native certificate stage is required")
    }
    let evidence = try JSON.decode(CertificateEvidence.self, from: JSON.encode(result))
    func file(_ stage: BaseBuildRecipe.Stage) throws -> URL {
      guard let record = recipe.steps.first(where: { $0.stage == stage })?.files["plan"] else {
        throw MisoError.invalid("Missing \(stage.rawValue) plan")
      }
      return try Artifacts.resolve(record, under: inputs, cancellation: cancellation)
    }
    let ruby = try JSON.read(BaseRuby.Plan.self, from: file(.ruby))
    try ruby.validate()
    let packages = try JSON.read(BasePackageInputs.Plan.self, from: file(.packages))
    try packages.validate()
    let caFile = try file(.certificates)
    let ca = try JSON.read(BaseCAInputs.Plan.self, from: caFile)
    try ca.validate()
    guard UUID(uuidString: evidence.bootSession) != nil, !evidence.baseComplete,
      evidence.defaultPythonFingerprintsVerified, evidence.details.targetOpenSSLVerified,
      evidence.details.targetPythonVerified,
      try SafeFile.sha256(caFile) == evidence.details.planSHA256
    else {
      throw MisoError.invalid("The native certificate evidence does not match the recipe")
    }
    let plan = try BaseCleanup.plan(
      target: recipe.target, ruby: ruby, packages: packages, ca: ca, certificates: evidence.details)
    try SafeFile.writeNew(JSON.encode(plan), to: output)
    return plan
  }

  public struct Receipt: Encodable {
    let details: BaseCleanup.Details
    let bootSession: String
    let inventorySHA256: String
    let baseComplete = false
  }

  public static func run(
    plan url: URL, planSHA256: String, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    let plan = try BootedBaseGuest.tahoePlan(
      BaseCleanup.Plan.self, url: url, sha256: planSHA256, target: \.target)
    try plan.validate()
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-cleanup", cancellation: cancellation)
    return try journal.perform {
      let guest = try BootedBaseGuest(username: username, journal: journal)
      try guest.requireSystemProtections()
      let result = try BaseCleanup.clean(
        plan, data: guest.data, account: guest.account, journal: journal
      ) {
        name, arguments, _, timeout, _ in try guest.run(name, arguments, timeout: timeout)
      }
      for path in BaseCleanup.cachePaths(username: username) where try guest.data.contains(path) {
        throw MisoError.invalid("Guest cache remains: \(path)")
      }
      guard try SafeFile.sha256(url) == planSHA256 else {
        throw MisoError.invalid("Cleanup plan changed")
      }
      let bytes = try JSON.encode(result.payload)
      try SafeFile.writeNew(bytes, to: output.appendingPathComponent("cleanup-payload.json"))
      return Receipt(
        details: .init(
          plan: plan, planSHA256: planSHA256, removedEntries: result.removed,
          payloadEntries: result.payload.values.reduce(0) { $0 + $1.count },
          detachedPayloadVerified: false, dependencyCheckPassed: true, linkageCheckPassed: true,
          rubyExtensionsVerified: true, pythonTrustVerified: true),
        bootSession: guest.bootSession, inventorySHA256: SafeFile.sha256(bytes))
    }
  }
}
