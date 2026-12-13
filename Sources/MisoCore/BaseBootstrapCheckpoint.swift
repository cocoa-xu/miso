import Foundation

struct BaseBootstrapCheckpoint: Codable, Equatable {
  static let bundle = "02-bootstrap/bundle"
  static let stages = ["base-static", "base-bootstrap"]
  private static let evidencePaths = [
    "01-static/journal.json", "01-static/bundle/manifest.json",
    "02-bootstrap/journal.json", "02-bootstrap/bundle/manifest.json",
    "02-bootstrap/bootstrap-payload.json",
  ]
  let vanilla: ImageBundle.FileRecord
  let evidence: [ImageBundle.FileRecord]

  static func record(folder: URL, vanilla: ImageBundle.FileRecord, cancellation: CancellationToken)
    throws -> Self
  {
    let volume = try GuestVolume(folder)
    return try Self(
      vanilla: vanilla,
      evidence: Self.evidencePaths.map {
        try Artifacts.record(volume.path($0), relativeTo: folder, cancellation: cancellation)
      })
  }

  private struct Summary: Decodable {
    let target: MacOSRelease
    let recipeSHA256, bundle: String
    let files: [ImageBundle.FileRecord]
    let stages: [String]
    let baseComplete, runtimeVerified, vmStarted: Bool
    let checkpoint: BaseBootstrapCheckpoint
  }

  static func requireSeparate(folder: URL, output: URL) throws {
    let saved = folder.resolvingSymlinksInPath().pathComponents
    let destination =
      output.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents + [
        output.lastPathComponent
      ]
    guard !saved.starts(with: destination), !destination.starts(with: saved)
    else { throw MisoError.invalid("Build output overlaps the prepared bootstrap") }
  }

  static func resume(
    folder: URL, journalSHA256: String, source: ImageBundle.FileRecord, target: MacOSRelease,
    recipeSHA256: String, output: URL, cancellation: CancellationToken
  ) throws -> URL {
    try SafeFile.validateSHA256(journalSHA256)
    let volume = try GuestVolume(folder)
    try requireSeparate(folder: folder, output: output)
    let data = try SafeFile.read(volume.path("journal.json"), limit: 16 << 20)
    guard SafeFile.sha256(data) == journalSHA256 else {
      throw MisoError.invalid("Bootstrap journal digest mismatch")
    }
    let journal = try JSON.decode(ExecutionJournal.Record.self, from: data)
    guard journal.schemaVersion == 1, journal.operation == "base-build-bootstrap",
      journal.status == .complete,
      !journal.vmStarted, let result = journal.result
    else { throw MisoError.invalid("Expected a completed stopped bootstrap checkpoint") }
    let receipt = try JSON.decode(Summary.self, from: JSON.encode(result))
    guard receipt.target == target, receipt.recipeSHA256 == recipeSHA256,
      receipt.bundle == bundle, receipt.stages == stages, !receipt.baseComplete,
      !receipt.runtimeVerified, !receipt.vmStarted,
      receipt.checkpoint
        == (try record(folder: folder, vanilla: source, cancellation: cancellation))
    else { throw MisoError.invalid("Prepared bootstrap source, recipe or evidence changed") }
    let image = try volume.directory(bundle).url
    let manifest = try JSON.read(
      [String: JSONValue].self, from: volume.path(bundle + "/manifest.json"))
    guard manifest["base_stages"] == .array(stages.map(JSONValue.string)),
      manifest["construction_vm_started"] == .bool(false),
      manifest["runtime_verified"] == .bool(false),
      manifest["base_complete"] != .bool(true),
      manifest["target"]
        == .object(["version": .string(target.version), "build": .string(target.build)]),
      try ImageBundle.verify(image, cancellation: cancellation).files == receipt.files
    else {
      throw MisoError.invalid("Prepared bootstrap image differs from its construction receipt")
    }
    return image
  }
}
