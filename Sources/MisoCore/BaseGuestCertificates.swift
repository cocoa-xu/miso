import Darwin
import Foundation
import Security

extension BaseCertificates {
  enum Execution {
    case offline(GuestExecution)
    case booted(BootedBaseGuest)

    var data: GuestVolume {
      switch self {
      case .offline(let guest): guest.data
      case .booted(let guest): guest.data
      }
    }

    var account: BaseImageStage.Account {
      switch self {
      case .offline(let guest): guest.account
      case .booted(let guest): guest.account
      }
    }

    var isOffline: Bool {
      if case .offline = self { return true }
      return false
    }

    @discardableResult
    func run(
      _ name: String, arguments: [String], capability: GuestExecution.Capability = .readOnly,
      timeout: TimeInterval = 90
    ) throws -> String {
      switch self {
      case .offline(let guest):
        return try guest.run(name, arguments: arguments, capability: capability, timeout: timeout)
      case .booted(let guest):
        return try guest.run(name, arguments, timeout: timeout)
      }
    }

    func verifyTrustConfiguration() throws {
      guard !(try data.contains("Library/Security/Trust Settings/Admin.plist")) else {
        throw MisoError.invalid("Custom administrator trust settings require an explicit adapter")
      }
      switch self {
      case .offline:
        guard !(try data.contains("Library/Keychains/System.keychain")) else {
          throw MisoError.invalid("Custom system trust requires an explicit adapter")
        }
      case .booted:
        var settings: CFArray?
        let status = SecTrustSettingsCopyCertificates(.admin, &settings)
        guard
          status == errSecNoTrustSettings
            || (status == errSecSuccess && settings.map(CFArrayGetCount) == 0)
        else { throw MisoError.invalid("The booted guest has administrator trust settings") }
      }
    }

    func publish(_ pem: Data, fingerprints: [String], python: String) throws {
      switch self {
      case .offline:
        try data.write(destination, data: pem, uid: account.uid, gid: account.gid)
        let count = try run(
          "ca-target-python",
          arguments: [
            python, "-I", "-c",
            "import ssl; print(ssl.create_default_context().cert_store_stats()['x509_ca'])",
          ], capability: .base)
        guard Int(count) == fingerprints.count else {
          throw MisoError.invalid("Target Python CA count differs")
        }
      case .booted:
        let path = try data.path(destination)
        let before = try SafeFile.read(path, limit: 16 << 20)
        let metadata = try FileMetadata.inspect(path)
        guard metadata.st_uid == account.uid, metadata.st_gid == account.gid,
          metadata.st_mode == S_IFREG | 0o644
        else { throw MisoError.invalid("Unexpected Homebrew CA file ownership or mode") }
        let original = try CertificatePEM.decode(before).map(SafeFile.sha256)
        try BaseGuestCertificates.validateExisting(original, desired: fingerprints)
        let probe = """
          import hashlib, ssl
          certs = ssl.create_default_context().get_ca_certs(binary_form=True)
          print("\\n".join(sorted(hashlib.sha256(cert).hexdigest() for cert in certs)))
          """
        let command = [python, "-I", "-c", probe]
        let prior = try run("ca-python-before", arguments: command)
        guard prior.split(separator: "\n").map(String.init) == Array(Set(original)).sorted() else {
          throw MisoError.invalid("Default Python trust differs from the existing Homebrew bundle")
        }
        guard try SafeFile.read(path, limit: 16 << 20) == before else {
          throw MisoError.invalid("Homebrew CA bundle changed before publication")
        }
        try data.write(destination, data: pem, uid: account.uid, gid: account.gid)
        do {
          let after = try run("ca-python-after", arguments: command)
          guard after.split(separator: "\n").map(String.init) == fingerprints,
            try SafeFile.read(path, limit: 16 << 20) == pem
          else { throw MisoError.invalid("Default Python CA fingerprints differ from the plan") }
        } catch {
          if try SafeFile.read(path, limit: 16 << 20) == pem {
            try data.write(destination, data: before, uid: account.uid, gid: account.gid)
          }
          throw error
        }
      }
    }
  }
}

public enum BaseGuestCertificates {
  public struct Receipt: Encodable {
    let details: BaseCertificates.Details
    let bootSession: String
    let verifiedSnapshotFiles: Int
    let defaultPythonFingerprintsVerified = true
    let baseComplete = false
  }

  static func validateExisting(_ existing: [String], desired: [String]) throws {
    guard !existing.isEmpty, !desired.isEmpty, Set(existing).isSubset(of: Set(desired)) else {
      throw MisoError.invalid("Existing CA bundle contains additional trust anchors")
    }
  }

  public static func install(
    plan: URL, planSHA256: String, inputs: URL, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    guard geteuid() == 0 else { throw MisoError.invalid("Run as root inside the guest") }
    try SafeFile.validateSHA256(planSHA256)
    guard try SafeFile.sha256(plan) == planSHA256,
      output.standardized.path != inputs.standardized.path,
      !output.standardized.path.hasPrefix(inputs.standardized.path + "/")
    else { throw MisoError.invalid("CA plan identity or evidence destination differs") }
    let verified = try BaseCAInputs.load(plan: plan, inputs: inputs, cancellation: cancellation)
    let host = try HostInfo.current()
    guard BootedBaseGuest.supports(plan: verified.plan.target, host: host)
    else { throw MisoError.invalid("Unsupported native CA target") }
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-certificates", cancellation: cancellation)
    return try journal.perform {
      let guest = try BootedBaseGuest(username: username, journal: journal)
      try guest.requireSystemProtections()
      let system = try GuestVolume(URL(fileURLWithPath: "/"))
      let certs = try BaseCertificates.inspectSystem(
        verified, system: system, cancellation: cancellation)
      let details = try BaseCertificates.install(
        verified, certificates: certs, planHash: planSHA256, guest: .booted(guest))
      guard try SafeFile.sha256(plan) == planSHA256 else {
        throw MisoError.invalid("CA plan changed")
      }
      _ = try BaseCAInputs.load(plan: plan, inputs: inputs, cancellation: cancellation)
      return Receipt(
        details: details, bootSession: guest.bootSession,
        verifiedSnapshotFiles: verified.snapshot.files.count)
    }
  }
}
