import ArgumentParser
import Darwin
import Foundation
import MisoCore

struct IPSW: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "ipsw",
    abstract: "Inspect restore archives and collect exact-build profile inputs.",
    subcommands: [Inspect.self, Extract.self, Profile.self])

  struct Profile: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Calculate profile hashes and version stamps, including for unregistered builds.")
    @Argument(help: "Local Apple silicon IPSW.") var archive: String
    @Option(help: "YAML output file; defaults to <IPSW name>.profile.yaml beside the IPSW.")
    var output: String?

    mutating func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      let input = fileURL(archive)
      let destination =
        output.map(fileURL)
        ?? input.deletingPathExtension().appendingPathExtension("profile.yaml")
      guard !FileManager.default.fileExists(atPath: destination.path) else {
        throw ValidationError("Profile output already exists: \(destination.path)")
      }
      let workspace: URL = try {
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
          throw MisoError.system("Resolve temporary directory", errno)
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
          .appendingPathComponent("miso-profile-" + UUID().uuidString)
      }()
      do {
        let report = try await IPSWProfile.inspect(
          input, output: workspace, cancellation: cancellation.token)
        try ImageProfile.generated(from: report).write(to: destination)
        try FileManager.default.removeItem(at: workspace)
        try printJSON(["profile": destination.path, "build": report.target.build])
      } catch {
        FileHandle.standardError.write(Data("Profile inspection logs: \(workspace.path)\n".utf8))
        throw error
      }
    }
  }

  struct Inspect: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Validate restore metadata and component membership.")
    @Argument var archive: String
    @Flag(help: "Hash the complete archive and require the profile's exact SHA-256.")
    var verifyDigest = false

    func run() throws {
      try printJSON(RestoreInspection.inspect(fileURL(archive), verifyDigest: verifyDigest))
    }
  }

  struct Extract: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Extract one regular member using a pinned member or complete archive SHA-256.")
    @Argument var archive: String
    @Option var member: String
    @Option var output: String
    @Option(help: "Expected member SHA-256.") var sha256: String?
    @Option(help: "Expected complete IPSW SHA-256; required when the member digest is omitted.")
    var archiveSha256: String?

    func run() throws {
      try printJSON(
        IPSWArchive(fileURL(archive), expectedSHA256: archiveSha256).extract(
          member, to: fileURL(output), expectedSHA256: sha256))
    }
  }
}
