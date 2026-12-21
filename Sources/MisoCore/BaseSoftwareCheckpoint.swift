import Foundation

enum BaseSoftwareCheckpoint {
  static let stages = Array(BaseBuildRecipe.Stage.allCases.prefix(7))
  static let bundle = "07-gcm/bundle"

  struct StageReceipt: Decodable {
    let target: MacOSRelease
    let sourceManifest: ImageBundle.FileRecord
    let files: [ImageBundle.FileRecord]
    let originalsUnchanged, baseComplete, runtimeVerified: Bool
    let vmStarted: Bool?
  }

  static func validate(
    folder: URL, journalSHA256: String, source: ImageBundle.FileRecord,
    recipe: BaseBuildRecipe
  ) throws -> StageReceipt {
    try SafeFile.validateSHA256(journalSHA256)
    let volume = try GuestVolume(folder)
    let build = try JSON.read(ExecutionJournal.Record.self, from: volume.path("journal.json"))
    guard build.operation == "base-build", [.failed, .cancelled].contains(build.status),
      !build.vmStarted,
      build.metadata["completedStages"] == .array(stages.map { .string($0.operation) }),
      build.metadata["recipe"] == (try JSON.decode(JSONValue.self, from: JSON.encode(recipe)))
    else { throw MisoError.invalid("Expected matching stopped Base software stages") }
    var previous = source
    var last: StageReceipt?
    for (index, stage) in stages.enumerated() {
      let name = String(format: "%02d-%@", index + 1, stage.rawValue)
      let bytes = try SafeFile.read(volume.path(name + "/journal.json"), limit: 16 << 20)
      if stage == .gcm, SafeFile.sha256(bytes) != journalSHA256 {
        throw MisoError.invalid("Software checkpoint journal digest mismatch")
      }
      let journal = try JSON.decode(ExecutionJournal.Record.self, from: bytes)
      guard journal.operation == stage.operation, journal.status == .complete,
        !journal.vmStarted, let result = journal.result
      else { throw MisoError.invalid("Incomplete software checkpoint stage") }
      let receipt = try JSON.decode(StageReceipt.self, from: JSON.encode(result))
      let manifestURL = try volume.path(name + "/bundle/manifest.json")
      let manifest = try JSON.read([String: JSONValue].self, from: manifestURL)
      guard receipt.target == recipe.target, receipt.sourceManifest == previous,
        receipt.originalsUnchanged, !receipt.baseComplete, !receipt.runtimeVerified,
        receipt.vmStarted == false || (stage == .static && receipt.vmStarted == nil),
        manifest["target"] == (try JSON.decode(JSONValue.self, from: JSON.encode(recipe.target))),
        manifest["files"] == (try JSON.decode(JSONValue.self, from: JSON.encode(receipt.files))),
        manifest["base_stages"] == .array(stages.prefix(index + 1).map { .string($0.operation) }),
        manifest["construction_vm_started"] == .bool(false),
        manifest["runtime_verified"] == .bool(false), manifest["base_complete"] == .bool(false)
      else { throw MisoError.invalid("Software checkpoint lineage differs") }
      previous = try Artifacts.record(manifestURL, relativeTo: manifestURL.deletingLastPathComponent())
      last = receipt
    }
    return last!
  }

  static func resume(
    folder: URL, journalSHA256: String, source: ImageBundle.FileRecord,
    recipe: BaseBuildRecipe, output: URL, cancellation: CancellationToken
  ) throws -> URL {
    try BaseBootstrapCheckpoint.requireSeparate(folder: folder, output: output)
    let receipt = try validate(folder: folder, journalSHA256: journalSHA256, source: source, recipe: recipe)
    let image = try GuestVolume(folder).directory(bundle).url
    guard try ImageBundle.verify(image, cancellation: cancellation).files == receipt.files else {
      throw MisoError.invalid("Software checkpoint image differs from its receipt")
    }
    return image
  }
}
