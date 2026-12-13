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
      let host = journal.record.host
      guard selection.xcode == nil, host.architecture == "arm64",
        host.productVersion == selection.target.version, host.productBuild == selection.target.build
      else { throw MisoError.invalid("Expected booted Base selection target") }
      guard getuid() != 0, geteuid() == getuid() else {
        throw MisoError.invalid("Run bottle verification as the guest user")
      }
      let username = NSUserName()
      let home = NSHomeDirectory()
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
      func read(_ name: String, _ tool: String, _ arguments: [String]) throws -> String {
        let log = try journal.run(name, NativeCommand(tool, arguments: arguments, timeout: 300))
        return String(decoding: try SafeFile.read(log, limit: 4 << 20), as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let virtualized = try read(
        "virtual-machine", "/usr/sbin/sysctl", ["-n", "kern.hv_vmm_present"])
      let session = try read("boot-session", "/usr/sbin/sysctl", ["-n", "kern.bootsessionuuid"])
      guard virtualized == "1", let boot = UUID(uuidString: session) else {
        throw MisoError.invalid("Expected a virtual Mac")
      }
      func probe(_ name: String, _ arguments: [String]) throws -> String {
        try read(
          name, "/usr/bin/env",
          [
            "-i", "HOME=\(home)", "USER=\(username)", "LOGNAME=\(username)", "GIT_OPTIONAL_LOCKS=0",
            "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
            "/usr/bin/sandbox-exec", "-D", "PREFIX=/opt/homebrew",
            "-D", "DATA_PREFIX=/System/Volumes/Data/opt/homebrew", "-p",
            BaseGuestBootstrap.probeSandbox,
          ] + arguments)
      }
      func brew(_ name: String, _ arguments: [String]) throws -> String {
        try probe(name, GuestExecution.brewArguments(arguments, username: username))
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
        let result = try probe("probe-\(item.name)", item.arguments)
        guard !result.isEmpty else { throw MisoError.invalid("Empty formula probe: \(item.name)") }
        results[item.name] = result
      }
      results["linkage"] = try brew("linkage", ["linkage", "--test"])
      return Receipt(
        target: selection.target, bootSession: boot, selectionSHA256: sha256, installed: expected,
        probes: results)
    }
  }
}
