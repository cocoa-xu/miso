import Darwin
import Foundation

public enum HomebrewRuntimeVerification {
  public struct Receipt: Encodable {
    let target: MacOSRelease
    let bootSession: UUID
    let selectionSHA256: String
    let installed: [String: String]
    let probes: [String: String]
  }

  static func validateInstalled(_ actual: [String: String], expected: [String: String]) throws {
    guard !expected.isEmpty else { throw MisoError.invalid("Empty bottle selection") }
    for (name, version) in expected {
      guard actual[name] == version else {
        throw MisoError.invalid(
          "Expected \(name) \(version), found \(actual[name] ?? "no installed keg")")
      }
    }
  }

  public static func run(
    selection file: URL, sha256: String, output: URL, cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    try SafeFile.validateSHA256(sha256)
    let bytes = try SafeFile.read(file, limit: 32 << 20)
    guard SafeFile.sha256(bytes) == sha256 else {
      throw MisoError.invalid("Bottles selection digest mismatch")
    }
    let selection = try JSON.decode(HomebrewBottleInputs.Selection.self, from: bytes)
    let journal = try ExecutionJournal(
      output: output, operation: "verify-runtime-bottles", cancellation: cancellation)
    return try journal.perform {
      guard selection.xcode == nil else { throw MisoError.invalid("Expected a Base selection") }
      let guest = try HomebrewBootedGuest(target: selection.target, journal: journal)
      let formulae = selection.payloads.map(\.formula)
      var expected: [String: String] = [:]
      for formula in formulae {
        try PackageRequest(name: formula.name, version: formula.version).validate()
        guard formula.revision >= 0,
          expected.updateValue(formula.kegVersion, forKey: formula.name) == nil
        else {
          throw MisoError.invalid("Invalid or duplicate bottle selection")
        }
      }
      func brew(_ name: String, _ arguments: [String]) throws -> String {
        try guest.brew(name, arguments, readOnly: true)
      }
      guard try brew("prefix", ["--prefix"]) == "/opt/homebrew" else {
        throw MisoError.invalid("Unexpected Homebrew prefix")
      }
      let actual = try BaseBottles.installedVersions(
        brew("versions", ["list", "--formula", "--versions"]))
      try validateInstalled(actual, expected: expected)
      let prefix = try GuestVolume(URL(fileURLWithPath: "/opt/homebrew"))
      for (name, version) in expected {
        let tab = try JSON.read(
          JSONValue.self, from: prefix.path("Cellar/\(name)/\(version)/INSTALL_RECEIPT.json"))
        guard case .object(let fields) = tab, fields["poured_from_bottle"] == .bool(true) else {
          throw MisoError.invalid("Expected an installed bottle receipt for \(name)")
        }
      }
      guard try brew("missing", ["missing"]).isEmpty else {
        throw MisoError.invalid("Missing formula dependencies")
      }
      var results: [String: String] = [:]
      for item in try HomebrewLifecycle.probes(formulae) {
        let result = try guest.run("probe-\(item.name)", item.arguments, readOnly: true)
        guard !result.isEmpty else { throw MisoError.invalid("Empty formula probe: \(item.name)") }
        results[item.name] = result
      }
      results["linkage"] = try brew("linkage", ["linkage", "--test"])
      return Receipt(
        target: selection.target, bootSession: guest.bootSession, selectionSHA256: sha256,
        installed: expected,
        probes: results)
    }
  }
}
