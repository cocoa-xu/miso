import Darwin
import Foundation

public enum BaseGuestGCM {
  public struct Receipt: Encodable {
    let plan: BaseGCMInputs.Plan
    let planSHA256: String
    let bootSession: String
    let runtimeVersion: String
    let signedPayloadEntries: Int
    let inventorySHA256: String
    let gitConfigurationVerified = true
    let caskRegistrationVerified = true
    let vendorPackageReceiptInstalled = false
    let packagePostinstallExecuted = false
    let baseComplete = false
  }

  public static func install(
    plan planURL: URL, planSHA256: String, inputs: URL, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    guard geteuid() == 0 else { throw MisoError.invalid("Run as root inside the guest") }
    try SafeFile.validateSHA256(planSHA256)
    guard try SafeFile.sha256(planURL) == planSHA256 else {
      throw MisoError.invalid("Credential manager plan SHA-256 differs")
    }
    let plan = try BaseGCMInputs.verify(plan: planURL, inputs: inputs, cancellation: cancellation)
    let host = try HostInfo.current()
    guard host.architecture == "arm64",
      plan.target == MacOSRelease(version: host.productVersion, build: host.productBuild)
    else { throw MisoError.invalid("Credential manager guest target differs from the plan") }
    guard output.standardized.path != inputs.standardized.path,
      !output.standardized.path.hasPrefix(inputs.standardized.path + "/")
    else { throw MisoError.invalid("Guest evidence must be outside the credential manager inputs") }
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-gcm", cancellation: cancellation)
    return try journal.perform {
      let guest = try BootedBaseGuest(username: username, journal: journal)
      let data = guest.data
      let cask = "opt/homebrew/Caskroom/git-credential-manager"
      let metadata = "Users/\(username)/base-inputs/git-credential-manager.json"
      let configuration = "Users/\(username)/.gitconfig"
      let vendorReceipt = "private/var/db/receipts/" + BaseGCMPackage.identifier
      for path in [
        BaseGCMPackage.prefix, "usr/local/bin/git-credential-manager", cask, metadata,
        vendorReceipt + ".bom", vendorReceipt + ".plist",
      ] {
        guard !(try data.contains(path)) else {
          throw MisoError.invalid("Credential manager destination already exists: \(path)")
        }
      }
      let package = try Artifacts.resolve(plan.package, under: inputs, cancellation: cancellation)
      let prepared = try BaseGCMPackage.prepare(package, version: plan.version, journal: journal)
      let tapRevision = try BaseGCMInputs.metadata(plan, inputs: inputs).tapRevision
      try BaseGCM.installPayload(prepared, data: data, cancellation: cancellation)
      try BaseGCM.configure { name, arguments, codes in
        try guest.run(name, arguments, expectedExitCodes: codes)
      }
      try BaseGCM.registerCask(
        plan, inputs: inputs, tapRevision: tapRevision, data: data, account: guest.account
      ) {
        name, arguments in try guest.run(name, arguments)
      }
      let runtime = try guest.run(
        "gcm-installed-version", ["/usr/local/bin/git-credential-manager", "--version"])
      guard runtime.components(separatedBy: "+").first == plan.version else {
        throw MisoError.invalid("Credential manager runtime version differs: \(runtime)")
      }
      let payload = try BaseFileTree.inventory(
        data, path: BaseGCMPackage.prefix, cancellation: cancellation)
      guard payload == prepared.inventory else {
        throw MisoError.invalid("Installed credential manager payload differs")
      }
      let inventory = [
        BaseGCMPackage.prefix: payload,
        cask: try BaseFileTree.inventory(data, path: cask, cancellation: cancellation),
      ]
      try BaseGCM.verifyOwnership(
        data, inventory: inventory, files: [metadata, configuration], account: guest.account)
      guard !(try data.contains(vendorReceipt + ".bom")),
        !(try data.contains(vendorReceipt + ".plist")),
        try SafeFile.sha256(planURL) == planSHA256
      else {
        throw MisoError.invalid("Unexpected vendor receipt or modified credential manager plan")
      }
      _ = try BaseGCMInputs.verify(plan: planURL, inputs: inputs, cancellation: cancellation)
      let manifest = try JSON.encode(inventory)
      try SafeFile.writeNew(manifest, to: output.appendingPathComponent("gcm-payload.json"))
      return Receipt(
        plan: plan, planSHA256: planSHA256, bootSession: guest.bootSession,
        runtimeVersion: runtime, signedPayloadEntries: payload.count,
        inventorySHA256: SafeFile.sha256(manifest))
    }
  }
}
