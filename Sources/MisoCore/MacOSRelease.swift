import Foundation

public struct MacOSVersion: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
  public let major: Int
  public let minor: Int
  public let patch: Int

  public init(_ value: String) throws {
    guard
      value.range(of: #"\A[1-9][0-9]*(\.(0|[1-9][0-9]*)){1,2}\z"#, options: .regularExpression)
        != nil
    else {
      throw MisoError.invalid("Expected a numeric macOS major.minor[.patch] version")
    }
    let fields = value.split(separator: ".").compactMap { Int($0) }
    guard fields.count == value.split(separator: ".").count else {
      throw MisoError.invalid("macOS version component is too large")
    }
    major = fields[0]
    minor = fields[1]
    patch = fields.count == 3 ? fields[2] : 0
  }

  public var description: String { patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)" }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
  }

  public static func requireUpgrade(from source: String, to target: String) throws {
    let old = try Self(source)
    let new = try Self(target)
    guard old.major == new.major, old < new else {
      throw MisoError.unsupported(
        "only strictly newer releases within one macOS major version can be upgraded")
    }
  }
}

public struct MacOSRelease: Codable, Hashable, Sendable {
  public let version: String
  public let build: String

  public init(version: String, build: String) {
    self.version = version
    self.build = build
  }
}

public struct RestoreProfile: Codable, Equatable, Sendable {
  public enum Family: String, Codable, Sendable { case sequoia, tahoe, goldenGate }

  public let release: MacOSRelease
  public let family: Family
  public let ipswSHA256: String
  public let commandLineTools: CommandLineTools

  public struct CommandLineTools: Codable, Equatable, Sendable {
    public let product: String
    public let version: String
    public let sdk: String
  }

  public var productType: String { "VirtualMac2,1" }
  public var deviceClass: String { "vma2macosap" }
  public var chipID: Int { 0xFE00 }
  public var boardID: Int { 0x20 }
  public var securityDomain: Int { 1 }
  public var restoreVariant: String { "Customer Erase Install (IPSW)" }
  public var contentEncoding: String { "aea" }
  public var deferredFirmlinks: [String] { family == .tahoe ? ["/pkg"] : [] }
  public var containsLinuxTranslation: Bool { family == .goldenGate }

  public var requiredComponents: [String] {
    [
      "OS", "SystemVolume", "StaticTrustCache", "Ap,SystemVolumeCanonicalMetadata",
      "BaseSystem", "BaseSystemVolume", "Ap,BaseSystemTrustCache",
      "Cryptex1,AppOS", "Cryptex1,AppVolume", "Cryptex1,AppTrustCache",
      "Cryptex1,SystemOS", "Cryptex1,SystemVolume", "Cryptex1,SystemTrustCache",
      "LLB", "iBoot", "DeviceTree", "KernelCache", "AppleLogo", "RestoreRamDisk",
      "RestoreTrustCache",
    ]
  }

  public var setupCompletedKeys: [String] {
    let common = [
      "DidSeeCloudSetup", "DidSeePrivacy", "DidSeeSiriSetup", "DidSeeTouchIDSetup",
      "DidSeeAppearanceSetup", "DidSeeScreenTime", "DidSeeAccessibility",
      "DidSeeiCloudLoginForStorageServices", "DidSeeSyncSetup",
    ]
    return family == .sequoia
      ? common
      : common + [
        "DidSeeSyncSetup2", "DidSeeAppStore", "DidSeeApplePaySetup", "DidSeeActivationLock",
        "DidSeeTermsOfAddress", "DidSeeLockdownMode",
      ]
  }

  public var setupVersionKeys: [String] {
    var keys = ["LastSeenCloudProductVersion", "LastSeenDiagnosticsProductVersion"]
    if family != .sequoia {
      keys += [
        "LastSeenSiriProductVersion", "LastSeenIntelligenceProductVersion",
        "LastSeenAgeRangeSelectionProductVersion", "LastSeenSyncProductVersion",
        "LastSeeniCloudStorageServicesProductVersion",
      ]
      keys.append(
        family == .tahoe
          ? "DidSeeNewFeaturesProductVersion" : "LastSeenGlassTintUpsellProductVersion")
    }
    return keys
  }

  public static let supported: [Self] = [
    Self(
      release: .init(version: "15.6.1", build: "24G90"), family: .sequoia,
      ipswSHA256: "3d87686b691ac765eb6a6b3082b2334e2af9710096a00432dd519af89ff2ea78",
      commandLineTools: .init(
        product: "082-41241", version: "16.4.0.0.1.1747106510", sdk: "MacOSX15.5.sdk")),
    Self(
      release: .init(version: "26.6.2", build: "25G83"), family: .tahoe,
      ipswSHA256: "885503b7f4b06609e9a512f2befd40f59730640a3f1233e3892d60affdd51c95",
      commandLineTools: .init(
        product: "140-17812", version: "26.6.0.0.1781586589", sdk: "MacOSX26.5.sdk")),
    Self(
      release: .init(version: "27.0", build: "26A428"), family: .goldenGate,
      ipswSHA256: "2a5d3c695d501022b7fad9adaffcf2627bcb867d993fb5662dcd41bac99a2836",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.0.1", build: "26A434"), family: .goldenGate,
      ipswSHA256: "2f016638293c3e641b8b25391a76fbc16563b3711915a5551cf8aa0f5598a5c1",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.2", build: "26B118"), family: .goldenGate,
      ipswSHA256: "7e032d3fa312987640631c8b7117e63ba051e4a5e21a1c27e8a4a4b49704054d",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.2", build: "26B123"), family: .goldenGate,
      ipswSHA256: "6613b34e8589db2202a01ec37a2648afb141ece13428175183f8f3e38438534f",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.2.1", build: "26B131"), family: .goldenGate,
      ipswSHA256: "233e85a09887579d47d0b195e7db72be7f204261059c6946f719acf6b300814f",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.3", build: "26C5035r"), family: .goldenGate,
      ipswSHA256: "1f372fa17c2a6c7e10fd135213b928028e9fbe73d54b949deb6c04bea57c93fa",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "27.3", build: "26C60"), family: .goldenGate,
      ipswSHA256: "607bfa81fdb8879ce7ce4ce434bbf150ae3a5c6807e06c40c1ee2cf1d54cc5a2",
      commandLineTools: .init(
        product: "082-83364", version: "27.0.0.0.1788430756", sdk: "MacOSX27.0.sdk")),
    Self(
      release: .init(version: "26.6.1", build: "25G76"), family: .tahoe,
      ipswSHA256: "ebea9fbe4afd84eed0a4f9673b75cd0f46e15576e01615026368b6e5f1af0f03",
      commandLineTools: .init(
        product: "140-17812", version: "26.6.0.0.1781586589", sdk: "MacOSX26.5.sdk")),
    Self(
      release: .init(version: "26.6", build: "25G72"), family: .tahoe,
      ipswSHA256: "a8d59bdec11a16f704c1a41edc86461c77e71c790ac834a05266b9670287142c",
      commandLineTools: .init(
        product: "140-17812", version: "26.6.0.0.1781586589", sdk: "MacOSX26.5.sdk")),
    Self(
      release: .init(version: "26.5.2", build: "25F84"), family: .tahoe,
      ipswSHA256: "065abd295a1a456a46c1155217eab92ee95816520ec9aeed83f249f074f68a04",
      commandLineTools: .init(
        product: "140-17812", version: "26.6.0.0.1781586589", sdk: "MacOSX26.5.sdk")),
    Self(
      release: .init(version: "26.5.1", build: "25F80"), family: .tahoe,
      ipswSHA256: "83f53dc7f9cce465ba88dd487bda74ce60c5582fcd45251eeeb9aea7f5a72f4d",
      commandLineTools: .init(
        product: "140-17812", version: "26.6.0.0.1781586589", sdk: "MacOSX26.5.sdk")),
  ]

  public static func select(_ release: MacOSRelease) throws -> Self {
    guard let profile = supported.first(where: { $0.release == release }) else {
      throw MisoError.unsupported("restore target \(release.version)/\(release.build)")
    }
    return profile
  }
}

public struct UpgradeProfile: Codable, Equatable, Sendable {
  public let source: MacOSRelease
  public let target: MacOSRelease

  public static let supported: [Self] =
    [
      ("15.7.7", "24G720"), ("15.7.8", "24G824"), ("15.7.9", "24G830"), ("15.8", "24H23"),
    ].map {
      Self(
        source: .init(version: "15.6.1", build: "24G90"), target: .init(version: $0.0, build: $0.1))
    }
    + [
      Self(
        source: .init(version: "26.6.2", build: "25G83"),
        target: .init(version: "26.7", build: "25G229"))
    ]

  public static func select(source: MacOSRelease, target: MacOSRelease) throws -> Self {
    try MacOSVersion.requireUpgrade(from: source.version, to: target.version)
    guard let profile = supported.first(where: { $0.source == source && $0.target == target })
    else {
      throw MisoError.unsupported(
        "upgrade pair \(source.version)/\(source.build) -> \(target.version)/\(target.build)")
    }
    return profile
  }
}
