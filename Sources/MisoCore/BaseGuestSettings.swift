import Darwin
import Foundation

public enum BaseGuestSettings {
  static let volumes = ["/", "/System/Volumes/Data", "/System/Volumes/Preboot"]

  public struct Receipt: Encodable {
    let plan: BaseSystemSettings.Plan
    let planSHA256: String
    let bootSession: String
    let vendorBinary: ImageBundle.FileRecord
    let serviceFiles: [ImageBundle.FileRecord]
    let indexingDisabled: [String]
    let baseComplete = false
  }

  static func disabled(_ output: String, volume: String) -> Bool {
    let lines = output.split(separator: "\n").map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return lines == [volume + ":", "Indexing disabled."]
      || lines == [volume + ":", "Indexing and searching disabled."]
  }

  public static func run(
    plan url: URL, planSHA256: String, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    let plan = try BootedBaseGuest.tahoePlan(
      BaseSystemSettings.Plan.self, url: url, sha256: planSHA256, target: \.target)
    try plan.validate()
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-system-settings", cancellation: cancellation)
    return try journal.perform {
      let guest = try BootedBaseGuest(username: username, journal: journal)
      try guest.requireSystemProtections()
      let system = try GuestVolume(URL(fileURLWithPath: "/"))
      guard try SafeFile.sha256(system.path(BaseSystemSettings.mds)) == plan.mdsSHA256 else {
        throw MisoError.invalid("The guest Spotlight implementation differs from the plan")
      }
      let (vendor, paths) = try BaseSystemSettings.installServices(guest.data, plan: plan)
      let records = try paths.map { relative in
        let path = try guest.data.path(relative)
        try BaseSystemSettings.verifyMetadata(path, relative: relative)
        return try Artifacts.record(path, relativeTo: guest.data.root)
      }
      for (index, volume) in volumes.enumerated() {
        try journal.run(
          "disable-indexing-\(index)",
          NativeCommand(
            "/usr/bin/mdutil", arguments: ["-i", "off", volume], environment: ["LC_ALL": "C"]))
        let log = try journal.run(
          "verify-indexing-\(index)",
          NativeCommand(
            "/usr/bin/mdutil", arguments: ["-s", volume], environment: ["LC_ALL": "C"]))
        let status = String(decoding: try SafeFile.read(log, limit: 16 << 10), as: UTF8.self)
        guard disabled(status, volume: volume) else {
          throw MisoError.invalid(
            "Spotlight did not report disabled indexing for \(volume): \(status)")
        }
      }
      guard try SafeFile.sha256(url) == planSHA256,
        try Artifacts.record(guest.data.path(vendor.path), relativeTo: guest.data.root) == vendor
      else { throw MisoError.invalid("The settings plan or installed Tart binary changed") }
      return Receipt(
        plan: plan, planSHA256: planSHA256, bootSession: guest.bootSession, vendorBinary: vendor,
        serviceFiles: records, indexingDisabled: volumes)
    }
  }
}
