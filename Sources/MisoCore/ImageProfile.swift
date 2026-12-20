import Foundation
import Synchronization
import Yams

public struct ImageProfile: Codable, Equatable, Sendable {
  public struct Session: Codable, Equatable, Sendable {
    public let loginSHA256: String
    public let tccdSHA256: String
    public let schemaSHA256: String
    public let schemaVersion: Int
    public let versionNumber: Int
    public let buildNumber: Int
  }

  public let schemaVersion: Int
  public let restore: RestoreProfile
  public let session: Session?
  public let captureReminderSHA256: String?
  public let keepSiriControlIntents: Bool

  private static let additional = Mutex<[Self]>([])
  private static let bundled: [Self] = {
    do {
      guard let url = Bundle.module.url(forResource: "restore-profiles", withExtension: "yaml")
      else {
        throw MisoError.invalid("Missing bundled restore profiles")
      }
      let profiles = try YAMLDecoder().decode([Self].self, from: yaml(url))
      guard Set(profiles.map(\.restore.release)).count == profiles.count else {
        throw MisoError.invalid("Duplicate bundled restore profiles")
      }
      for profile in profiles { try profile.validate() }
      return profiles
    } catch {
      preconditionFailure("Invalid bundled restore profiles: \(error.localizedDescription)")
    }
  }()

  static var all: [Self] {
    let added = additional.withLock { $0 }
    let releases = Set(added.map(\.restore.release))
    return bundled.filter { !releases.contains($0.restore.release) } + added
  }

  static func find(_ target: MacOSRelease) -> Self? {
    all.first { $0.restore.release == target }
  }

  public static func read(_ url: URL) throws -> Self {
    let profile = try YAMLDecoder().decode(Self.self, from: yaml(url))
    try profile.validate()
    return profile
  }

  public static func load(_ url: URL) throws {
    let profile = try read(url)
    additional.withLock {
      $0.removeAll { $0.restore.release == profile.restore.release }
      $0.append(profile)
    }
  }

  public func write(to url: URL) throws {
    try validate()
    try SafeFile.writeNew(Data(YAMLEncoder().encode(self).utf8), to: url)
  }

  public static func generated(from report: IPSWProfile.Report) throws -> Self {
    let version = try MacOSVersion(report.target.version)
    let family: RestoreProfile.Family
    switch version.major {
    case 15: family = .sequoia
    case 26: family = .tahoe
    case 27...: family = .goldenGate
    default: throw MisoError.unsupported("restore profile family for \(report.target.version)")
    }
    guard let template = all.last(where: { $0.restore.family == family }) else {
      throw MisoError.unsupported("Command Line Tools configuration for \(family.rawValue)")
    }
    let profile = Self(
      schemaVersion: 1,
      restore: RestoreProfile(
        release: report.target, family: family, ipswSHA256: report.ipswSHA256,
        commandLineTools: template.restore.commandLineTools),
      session: Session(
        loginSHA256: report.loginSHA256, tccdSHA256: report.tccdSHA256,
        schemaSHA256: report.schemaSHA256, schemaVersion: report.schemaVersion,
        versionNumber: report.versionNumber, buildNumber: report.buildNumber),
      captureReminderSHA256: report.replaydSHA256, keepSiriControlIntents: family == .goldenGate)
    try profile.validate()
    return profile
  }

  func validate() throws {
    guard schemaVersion == 1 else { throw MisoError.unsupported("image profile schema") }
    let stamps = try IPSWProfile.versionStamps(restore.release)
    try SafeFile.validateSHA256(restore.ipswSHA256)
    guard CLTPins.packages[restore.commandLineTools.product] != nil else {
      throw MisoError.unsupported("image profile Command Line Tools product")
    }
    if let session {
      for digest in [session.loginSHA256, session.tccdSHA256, session.schemaSHA256] {
        try SafeFile.validateSHA256(digest)
      }
      guard (1...100).contains(session.schemaVersion), session.versionNumber == stamps.version,
        session.buildNumber == stamps.build
      else { throw MisoError.invalid("Image profile session schema or version stamps differ") }
    } else if restore.family == .goldenGate {
      throw MisoError.invalid("Golden Gate profiles require session metadata")
    }
    if let captureReminderSHA256 { try SafeFile.validateSHA256(captureReminderSHA256) }
  }

  private static func yaml(_ url: URL) throws -> String {
    guard let text = String(data: try SafeFile.read(url, limit: 1 << 20), encoding: .utf8) else {
      throw MisoError.invalid("Image profile must be UTF-8 YAML")
    }
    return text
  }
}
