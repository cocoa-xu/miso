import Foundation

public enum IPSWProfile {
  public struct Report: Codable, Sendable {
    public let target: MacOSRelease
    public let ipswSHA256: String
    public let loginSHA256: String
    public let tccdSHA256: String
    public let replaydSHA256: String
    public let schemaSHA256: String
    public let schemaVersion: Int
    public let versionNumber: Int
    public let buildNumber: Int
  }

  public static func inspect(
    _ source: URL, output: URL, cancellation: CancellationToken? = nil
  ) async throws -> Report {
    let journal = try ExecutionJournal(
      output: output, operation: "inspect-ipsw-profile", cancellation: cancellation)
    do {
      let archive = try IPSWArchive(source)
      let (target, member) = try select(
        manifest: RestoreInspection.plist(archive.read("BuildManifest.plist")),
        restore: RestoreInspection.plist(archive.read("Restore.plist")))
      try journal.setMetadata("target", value: target)
      try Artifacts.requireSpace(archive.memberSize(member) + (1 << 30), at: output)
      let digest = try journal.measure("hashSeconds", progress: "Hashing IPSW") {
        try archive.fingerprintSHA256(cancellation: journal.cancellation)
      }
      let encrypted = output.appendingPathComponent("system.dmg.aea")
      let image = output.appendingPathComponent("system.dmg")
      let extracted = try journal.measure("extractSeconds", progress: "Extracting System volume") {
        try archive.extract(member, to: encrypted, cancellation: journal.cancellation)
      }
      try journal.setMetadata("component", value: extracted)
      let key = try await AEA.decryptionKey(encrypted, cancellation: journal.cancellation)
      try Artifacts.requireSpace(1 << 30, at: output)
      let maximumBytes = min(128 << 30, try Artifacts.availableSpace(at: output) - (1 << 30))
      let decoded = try journal.measure("decodeSeconds", progress: "Decoding System volume") {
        try EncryptedArchive.decrypt(
          source: encrypted, output: image, key: key, maximumOutputBytes: maximumBytes,
          cancellation: journal.cancellation)
      }
      try journal.setMetadata("decoded", value: decoded)
      try FileManager.default.removeItem(at: encrypted)
      let mount = output.appendingPathComponent("system")
      let session = try DiskImageSession(
        image: image, readOnly: true, journal: journal, rawImage: true)
      let report = try session.withAttachment(requireGPT: false, mountPoint: mount) { _ in
        try inspectSystem(mount, target: target, ipswSHA256: digest)
      }
      try session.requireDetached()
      try FileManager.default.removeItem(at: image)
      try SafeFile.writeNew(JSON.encode(report), to: output.appendingPathComponent("profile.json"))
      try journal.finish(report)
      return report
    } catch {
      if journal.record.status == .running { try journal.fail(error) }
      throw error
    }
  }

  static func select(manifest: [String: Any], restore: [String: Any]) throws -> (
    MacOSRelease, String
  ) {
    guard let version = manifest["ProductVersion"] as? String,
      let build = manifest["ProductBuildVersion"] as? String,
      restore["ProductVersion"] as? String == version,
      restore["ProductBuildVersion"] as? String == build,
      RestoreInspection.integer(manifest["ManifestVersion"]) == 0,
      [manifest, restore].allSatisfy({
        ($0["SupportedProductTypes"] as? [String])?.contains("VirtualMac2,1") == true
      }),
      let identities = manifest["BuildIdentities"] as? [[String: Any]]
    else { throw MisoError.invalid("Missing or inconsistent virtual Mac restore metadata") }
    let target = MacOSRelease(version: version, build: build)
    _ = try versionStamps(target)
    let matches = identities.filter {
      let info = $0["Info"] as? [String: Any]
      return info?["DeviceClass"] as? String == "vma2macosap"
        && info?["Variant"] as? String == "Customer Erase Install (IPSW)"
    }
    guard matches.count == 1, let identity = matches.first,
      identity["Ap,ProductType"] as? String == "VirtualMac2,1",
      identity["ProductMarketingVersion"] as? String == version,
      let info = identity["Info"] as? [String: Any], info["BuildNumber"] as? String == build,
      info["RestoreBehavior"] as? String == "Erase", info["ContentEncoding"] as? String == "aea",
      let components = identity["Manifest"] as? [String: [String: Any]],
      let system = components["OS"]?["Info"] as? [String: Any],
      let path = system["Path"] as? String, path.hasSuffix(".aea")
    else { throw MisoError.invalid("Expected one matching encrypted System volume") }
    return (target, try SafeFile.relativePath(path))
  }

  static func inspectSystem(_ root: URL, target: MacOSRelease, ipswSHA256: String) throws -> Report
  {
    let system = try GuestVolume(root)
    let version = try system.plist("System/Library/CoreServices/SystemVersion.plist")
    guard version["ProductVersion"] as? String == target.version,
      version["ProductBuildVersion"] as? String == target.build
    else { throw MisoError.invalid("Mounted System volume differs from IPSW metadata") }
    let login = try system.path(OfflineSessionState.loginPath)
    let tccd = try system.path(OfflineSessionState.tccdPath)
    let replayd = try system.path("usr/libexec/replayd")
    for executable in [login, tccd, replayd] {
      try AppleCode.validate(executable, scope: .executable)
    }
    let schema = try tccSchema(in: SafeFile.read(tccd, limit: 64 << 20))
    let stamps = try versionStamps(target)
    return Report(
      target: target, ipswSHA256: ipswSHA256, loginSHA256: try SafeFile.sha256(login),
      tccdSHA256: try SafeFile.sha256(tccd), replaydSHA256: try SafeFile.sha256(replayd),
      schemaSHA256: schema.sha256, schemaVersion: schema.version,
      versionNumber: stamps.version, buildNumber: stamps.build)
  }

  static func tccSchema(in binary: Data) throws -> (version: Int, sha256: String) {
    guard binary.count <= 64 << 20 else { throw MisoError.invalid("TCC binary exceeds size limit") }
    let schemas = Set(
      binary.split(separator: 0).compactMap { bytes -> String? in
        guard bytes.starts(with: Data("CREATE TABLE IF NOT EXISTS admin".utf8)),
          let text = String(data: Data(bytes), encoding: .utf8),
          text.contains("CREATE TABLE IF NOT EXISTS access (")
        else { return nil }
        return text
      })
    guard schemas.count == 1, let schema = schemas.first else {
      throw MisoError.invalid("Missing or ambiguous TCC schema")
    }
    let expression = try NSRegularExpression(pattern: #"\('version', ([0-9]+)\)"#)
    let matches = expression.matches(in: schema, range: NSRange(schema.startIndex..., in: schema))
    guard matches.count == 1, let match = matches.first,
      let version = Int((schema as NSString).substring(with: match.range(at: 1)))
    else { throw MisoError.invalid("Missing or ambiguous TCC schema version") }
    let digest = SafeFile.sha256(Data(schema.utf8))
    _ = try BaseTCC.schema(in: binary, version: version, sha256: digest)
    return (version, digest)
  }

  static func versionStamps(_ target: MacOSRelease) throws -> (version: Int, build: Int) {
    let version = try MacOSVersion(target.version)
    let expression = try NSRegularExpression(
      pattern: #"\A([0-9]{1,3})([A-Z])([0-9]{1,5})([a-z]?)\z"#)
    guard version.major <= 255, version.minor <= 255, version.patch <= 255,
      let match = expression.firstMatch(
        in: target.build, range: NSRange(target.build.startIndex..., in: target.build))
    else { throw MisoError.invalid("Unsupported version stamp format") }
    let fields = (1...4).map { (target.build as NSString).substring(with: match.range(at: $0)) }
    guard let major = Int(fields[0]), let train = fields[1].utf8.first,
      let sequence = Int(fields[2])
    else { throw MisoError.invalid("Invalid build stamp") }
    let suffix = fields[3].utf8.first.map { Int($0) - 96 } ?? 0
    return (
      (version.major << 24) | (version.minor << 16) | (version.patch << 8),
      (major << 21) | ((Int(train) - 65) << 16) | (sequence << 5) | suffix
    )
  }
}
