import Foundation

enum SystemServiceRules {
  enum Scope: Equatable, Sendable {
    case major(Int)
    case minor(Int, Int)
    case patch(Int, Int, Int)
    case build(Int, Int, Int, String)

    var priority: Int {
      switch self {
      case .major: 1
      case .minor: 2
      case .patch: 3
      case .build: 4
      }
    }

    var description: String {
      switch self {
      case .major(let major): "major:\(major)"
      case .minor(let major, let minor): "minor:\(major).\(minor)"
      case .patch(let major, let minor, let patch): "patch:\(major).\(minor).\(patch)"
      case .build(let major, let minor, let patch, let build):
        "build:\(major).\(minor).\(patch)/\(build)"
      }
    }

    func matches(_ version: MacOSVersion, build: String) -> Bool {
      switch self {
      case .major(let major): version.major == major
      case .minor(let major, let minor): version.major == major && version.minor == minor
      case .patch(let major, let minor, let patch):
        version.major == major && version.minor == minor && version.patch == patch
      case .build(let major, let minor, let patch, let expected):
        version.major == major && version.minor == minor && version.patch == patch
          && build == expected
      }
    }
  }

  enum Action: Equatable, Sendable {
    case services([String], requirePresence: Bool = false)
    case skip(String)
  }

  struct Rule: Equatable, Sendable {
    let scope: Scope
    let action: Action
  }

  struct Match: Codable, Equatable, Sendable {
    let feature: String
    let scope: String?
    let status: String
    let reason: String?
    let services: [String]
  }

  struct Resolution: Sendable {
    var services: [String: SystemPolicy.ServiceState] = [:]
    var requiredServices: Set<String> = []
    var matches: [Match] = []
  }

  static func select(_ rules: [Rule], release: MacOSRelease) throws -> Rule? {
    let version = try MacOSVersion(release.version)
    guard !release.build.isEmpty else { throw MisoError.invalid("Missing target macOS build") }
    let candidates = rules.filter { $0.scope.matches(version, build: release.build) }
    guard let priority = candidates.map(\.scope.priority).max() else { return nil }
    let selected = candidates.filter { $0.scope.priority == priority }
    guard selected.count == 1 else {
      throw MisoError.invalid(
        "Ambiguous system service rules for \(release.version)/\(release.build)")
    }
    return selected[0]
  }

  static func resolve(
    _ policy: SystemPolicy, release: MacOSRelease?,
    rules: [String: [Rule]] = SystemServiceCatalog.rules
  ) throws -> Resolution {
    try policy.validate()
    var result = Resolution()
    for (feature, state) in policy.features.sorted(by: { $0.key < $1.key }) {
      guard let release else {
        throw MisoError.invalid("System feature policy requires the target macOS version and build")
      }
      guard let rule = try select(rules[feature] ?? [], release: release) else {
        result.matches.append(
          Match(
            feature: feature, scope: nil, status: "unsupported",
            reason: "No matching target macOS rule", services: []))
        continue
      }
      switch rule.action {
      case .skip(let reason):
        result.matches.append(
          Match(
            feature: feature, scope: rule.scope.description, status: "skipped",
            reason: reason, services: []))
      case .services(let labels, let requirePresence):
        for label in labels {
          if let previous = result.services[label], previous != state {
            throw MisoError.invalid("Conflicting feature states for system service \(label)")
          }
          result.services[label] = state
        }
        if requirePresence && state != .unchanged { result.requiredServices.formUnion(labels) }
        result.matches.append(
          Match(
            feature: feature, scope: rule.scope.description,
            status: state == .unchanged ? "unchanged" : "selected", reason: nil, services: labels))
      }
    }
    result.services.merge(policy.services) { _, explicit in explicit }
    result.requiredServices = result.requiredServices.filter { result.services[$0] != .unchanged }
    return result
  }

  static func target(system: GuestVolume, required: Bool) throws -> MacOSRelease? {
    let path = "System/Library/CoreServices/SystemVersion.plist"
    guard try system.contains(path) else {
      if required { throw MisoError.invalid("Target SystemVersion.plist is missing") }
      return nil
    }
    let metadata = try system.plist(path)
    guard let version = metadata["ProductVersion"] as? String,
      let build = metadata["ProductBuildVersion"] as? String, !build.isEmpty
    else { throw MisoError.invalid("Target macOS version or build is missing") }
    _ = try MacOSVersion(version)
    return MacOSRelease(version: version, build: build)
  }
}
