import Foundation

public enum HomebrewGuestFactory {
  public struct Receipt: Encodable {
    let target: MacOSRelease
    let bootSession: UUID
    let selectionSHA256: String
    let installed: [String: String]
    let postInstalled: [String]
  }

  public static func run(
    resolution: URL, bottles: URL, names: [String], expectedSHA256: String, output: URL,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    try SafeFile.validateSHA256(expectedSHA256)
    let selection = try HomebrewBottleInputs.load(
      resolution: resolution, bottles: bottles, names: names, cancellation: cancellation)
    let bytes = try JSON.encode(selection)
    guard selection.xcode == nil, !selection.payloads.isEmpty,
      BaseBootstrap.usesOfflineBootstrap(selection.target), SafeFile.sha256(bytes) == expectedSHA256
    else { throw MisoError.invalid("Expected a pinned Tahoe Base bottle selection") }
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-bottles", cancellation: cancellation)
    return try journal.perform {
      let guest = try HomebrewBootedGuest(target: selection.target, journal: journal)
      let core = try GuestVolume(
        URL(fileURLWithPath: "/opt/homebrew/Library/Taps/homebrew/homebrew-core"))
      let formulae = selection.payloads.map(\.formula)
      try HomebrewBottleInputs.verifyFormulaSources(
        formulae, core: core, cancellation: journal.cancellation)
      guard try guest.brew("prefix", ["--prefix"], readOnly: true) == "/opt/homebrew",
        try guest.brew("before", ["list", "--formula", "--versions"], readOnly: true).isEmpty
      else { throw MisoError.invalid("A clean Bootstrapped Homebrew prefix is required") }
      try SafeFile.writeNew(bytes, to: output.appendingPathComponent("bottles.json"))
      _ = try guest.brew("trust-core", ["trust", "homebrew/core"], readOnly: false)
      guard
        try guest.brew("verify-core", ["ruby", "-e", BaseBottles.coreTrustControl], readOnly: true)
          == "core trusted"
      else { throw MisoError.invalid("Homebrew core trust verification failed") }
      let staging = output.appendingPathComponent("bottles")
      try SafeFile.makeDirectory(staging)
      var expected: [String: String] = [:]
      for payload in selection.payloads {
        try journal.cancellation.check()
        let formula = payload.formula
        let origin = try Artifacts.resolve(
          payload.archive, under: bottles, cancellation: journal.cancellation)
        let archive = staging.appendingPathComponent(payload.filename)
        let sidecar = staging.appendingPathComponent(payload.sidecarName)
        try Artifacts.copy(
          origin, to: archive, maximumBytes: payload.archive.bytes,
          cancellation: journal.cancellation)
        guard try SafeFile.sha256(archive) == payload.archive.sha256 else {
          throw MisoError.invalid("Staged bottle checksum mismatch: \(formula.name)")
        }
        try SafeFile.writeNew(JSON.encode(payload.sidecar), to: sidecar)
        try BuildProgress.run("Install \(formula.name) \(formula.kegVersion)") {
          _ = try guest.brew(
            "install-bottle",
            ["install", "--ignore-dependencies", "--skip-post-install", archive.path],
            readOnly: false)
        }
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.removeItem(at: sidecar)
        expected[formula.name] = formula.kegVersion
      }
      let installed = try BaseBottles.installedVersions(
        guest.brew("after", ["list", "--formula", "--versions"], readOnly: true))
      guard installed == expected else {
        throw MisoError.invalid("Installed bottle versions differ from selection")
      }
      let postInstalled = formulae.filter(\.hasPostInstall).map(\.name)
      for name in postInstalled {
        _ = try guest.brew("post-install", ["postinstall", name], readOnly: false)
      }
      try HomebrewBottleInputs.verifyFormulaSources(
        formulae, core: core, cancellation: journal.cancellation)
      _ = try HomebrewRuntimeVerification.run(
        selection: output.appendingPathComponent("bottles.json"), sha256: expectedSHA256,
        output: output.appendingPathComponent("runtime"), cancellation: journal.cancellation)
      return Receipt(
        target: selection.target, bootSession: guest.bootSession, selectionSHA256: expectedSHA256,
        installed: installed, postInstalled: postInstalled)
    }
  }
}
