import Darwin
import Foundation
import Testing

@testable import MisoCore

private func buildRecipe() -> BaseBuildRecipe {
  BaseBuildRecipe(
    schemaVersion: 1, target: .init(version: "26.6.2", build: "25G83"), username: "admin",
    steps: BaseBuildRecipe.Stage.allCases.map { stage in
      .init(
        stage: stage,
        files: Dictionary(
          uniqueKeysWithValues: stage.fileKeys.map { key in
            (
              key,
              .init(
                path: stage == .bootstrap
                  ? "bootstrap/archive.json"
                  : stage == .bottles ? "bottles/resolution.json" : stage.rawValue + "-" + key,
                bytes: 1,
                sha256: String(repeating: "a", count: 64))
            )
          }),
        directories: Dictionary(
          uniqueKeysWithValues: stage.directoryKeys.map { ($0, "resources") }),
        formulae: stage == .bottles ? ["git", "node@24"] : nil)
    })
}

@Test func preparedSoftwareBindsEveryStageToTheParentRecipeAndDisk() throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let folder = temp.url.appendingPathComponent("prepared")
  let output = temp.url.appendingPathComponent("next")
  let recipe = buildRecipe()
  let build = try ExecutionJournal(output: folder, operation: "base-build")
  try build.setMetadata("recipe", value: recipe)
  try build.setMetadata("completedStages", value: BaseSoftwareCheckpoint.stages.map(\.operation))
  let source = ImageBundle.FileRecord(path: "manifest.json", bytes: 6, sha256: SafeFile.sha256(Data("parent".utf8)))
  var previous = source
  func value(_ input: some Encodable) throws -> JSONValue {
    try JSON.decode(JSONValue.self, from: JSON.encode(input))
  }
  for (index, stage) in BaseSoftwareCheckpoint.stages.enumerated() {
    let path = folder.appendingPathComponent(String(format: "%02d-%@", index + 1, stage.rawValue))
    let journal = try ExecutionJournal(output: path, operation: stage.operation)
    let image = path.appendingPathComponent("bundle")
    try SafeFile.makeDirectory(image)
    let files = try ImageBundle.requiredFiles.sorted().map { name in
      let file = image.appendingPathComponent(name)
      try SafeFile.writeNew(Data(name.utf8), to: file)
      return try Artifacts.record(file, relativeTo: image)
    }
    let manifest: [String: JSONValue] = [
      "schema_version": .integer(1), "files": try value(files), "target": try value(recipe.target),
      "base_stages": try value(BaseSoftwareCheckpoint.stages.prefix(index + 1).map(\.operation)),
      "construction_vm_started": .bool(false), "runtime_verified": .bool(false), "base_complete": .bool(false),
    ]
    try SafeFile.writeNew(JSON.encode(manifest), to: image.appendingPathComponent("manifest.json"))
    var receipt: [String: JSONValue] = [
      "target": try value(recipe.target), "files": try value(files), "sourceManifest": try value(previous),
      "originalsUnchanged": .bool(true), "baseComplete": .bool(false),
      "runtimeVerified": .bool(false), "vmStarted": .bool(false),
    ]
    if stage == .static { receipt.removeValue(forKey: "vmStarted") }
    try journal.finish(receipt)
    previous = try Artifacts.record(image.appendingPathComponent("manifest.json"), relativeTo: image)
  }
  try build.fail(MisoError.invalid("Stopped before security"))
  let pin = try SafeFile.sha256(folder.appendingPathComponent("07-gcm/journal.json"))
  let cancel = try CancellationToken()
  func resume(_ hash: String = pin, parent: ImageBundle.FileRecord = source,
              selected: BaseBuildRecipe = recipe, destination: URL = output) throws -> URL {
    try BaseSoftwareCheckpoint.resume(folder: folder, journalSHA256: hash, source: parent,
      recipe: selected, output: destination, cancellation: cancel)
  }
  let image = try resume()
  #expect(image == folder.appendingPathComponent(BaseSoftwareCheckpoint.bundle))
  #expect(throws: MisoError.self) { try resume(source.sha256) }
  #expect(throws: MisoError.self) { try resume(parent: previous) }
  let changed = BaseBuildRecipe(schemaVersion: 1, target: recipe.target, username: "other", steps: recipe.steps)
  #expect(throws: MisoError.self) { try resume(selected: changed) }
  #expect(throws: MisoError.self) { try resume(destination: folder.appendingPathComponent("next")) }
  let disk = image.appendingPathComponent("disk.img")
  try SafeFile.replace(Data("changed".utf8), at: disk)
  #expect(throws: MisoError.self) { try resume() }
  try SafeFile.replace(Data("disk.img".utf8), at: disk)
  let earlier = folder.appendingPathComponent("02-bootstrap/bundle/manifest.json")
  var manifest = try JSON.read([String: JSONValue].self, from: earlier)
  manifest["runtime_verified"] = .bool(true)
  try SafeFile.replace(JSON.encode(manifest), at: earlier)
  #expect(throws: MisoError.self) { try resume() }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MISO_SOFTWARE_CHECKPOINT"] != nil))
func nativeSoftwareCheckpointValidatesRetainedReceipts() throws {
  let environment = ProcessInfo.processInfo.environment
  let folder = URL(fileURLWithPath: try #require(environment["MISO_SOFTWARE_CHECKPOINT"]))
  let recipe = try JSON.read(BaseBuildRecipe.self,
    from: URL(fileURLWithPath: try #require(environment["MISO_SOFTWARE_RECIPE"])))
  let source = URL(fileURLWithPath: try #require(environment["MISO_SOFTWARE_PARENT"]))
  let parent = try Artifacts.record(source.appendingPathComponent("manifest.json"), relativeTo: source)
  let pin = try SafeFile.sha256(folder.appendingPathComponent("07-gcm/journal.json"))
  let receipt = try BaseSoftwareCheckpoint.validate(
    folder: folder, journalSHA256: pin, source: parent, recipe: recipe)
  #expect(receipt.target == recipe.target)
  #expect(receipt.originalsUnchanged && receipt.vmStarted == false)
}

@Test func baseRecipeRequiresEveryStageExactlyOnceInOrder() throws {
  let recipe = buildRecipe()
  try recipe.validate()
  for steps in [
    Array(recipe.steps.dropLast()), recipe.steps.reversed(), recipe.steps + [recipe.steps[0]],
  ] {
    let invalid = BaseBuildRecipe(
      schemaVersion: 1, target: recipe.target, username: "admin", steps: Array(steps))
    #expect(throws: (any Error).self) { try invalid.validate() }
  }
  let original = recipe.steps[0]
  var files = original.files
  files["source"] = original.files["runner"]
  #expect(throws: (any Error).self) {
    try BaseBuildRecipe.Step(stage: .static, files: files, directories: [:], formulae: nil)
      .validate()
  }
  #expect(throws: (any Error).self) {
    try BaseBuildRecipe.Step(
      stage: .bootstrap, files: [:], directories: ["archive": "../outside"], formulae: nil
    ).validate()
  }
}

@Test func baseRecipeArgumentsAreTypedAndDoNotInvokeAShell() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let volume = try GuestVolume(temporary.url)
  try volume.makeDirectories("resources", uid: getuid(), gid: getgid())
  try volume.makeDirectories("bootstrap", uid: getuid(), gid: getgid())
  try volume.makeDirectories("bottles", uid: getuid(), gid: getgid())
  let recipe = buildRecipe()
  for step in recipe.steps {
    let arguments = try recipe.arguments(for: step, inputs: volume, nodeFormula: "node@24")
    #expect(Array(arguments.prefix(step.stage.command.count)) == step.stage.command)
    #expect(arguments.contains("--username") == (step.stage != .settings))
    #expect(arguments.contains("--post-install") == (step.stage == .bottles))
    #expect(!arguments.contains("/bin/sh"))
    #expect(!arguments.contains("--source"))
    #expect(!arguments.contains("--output"))
    if step.stage == .static {
      #expect(arguments.contains("--runner-release"))
      #expect(!arguments.contains("--release"))
    }
  }
}

@Test @MainActor func baseRecipeRejectsMismatchedRuntimeAndAgentBindings() throws {
  try BasePipeline.verifyBindings(
    formulae: ["node@24", "python@3.14"], node: "node@24", python: "python@3.14",
    agents: ["0.15.0"], configuredAgents: ["0.15.0", "0.15.0"])
  for (formulae, agents, configured) in [
    (["node@24"], ["0.15.0"], ["0.15.0", "0.15.0"]),
    (["node@24", "python@3.14"], ["0.15.0"], ["0.10.0", "0.15.0"]),
    (["node@24", "python@3.14"], ["0.15.0", "0.10.0"], ["0.15.0", "0.15.0"]),
    (["node@24", "python@3.14"], [], ["0.15.0", "0.15.0"]),
  ] {
    #expect(throws: MisoError.self) {
      try BasePipeline.verifyBindings(
        formulae: formulae, node: "node@24", python: "python@3.14",
        agents: agents, configuredAgents: configured)
    }
  }
}

@Test @MainActor func recipeAssemblyPreservesTargetInputsAndRebindsSoftware() throws {
  let template = buildRecipe()
  let file = ImageBundle.FileRecord(
    path: "payload", bytes: 1, sha256: String(repeating: "a", count: 64))
  let preparation = BaseSoftwarePreparation.Receipt(
    schemaVersion: 1,
    request: .init(
      target: template.target, configuration: .init(), sources: .init(), bundlerVersion: nil,
      jobs: 4),
    coreRevision: String(repeating: "b", count: 40), versions: [:],
    receipts: BaseSoftwarePreparation.receiptPaths.map {
      .init(path: $0, bytes: file.bytes, sha256: file.sha256)
    }, softwareInputsComplete: true, completeBaseInputs: false,
    installationVerified: false, runtimeVerified: false)
  let runner = BaseRunnerResolution.Receipt(
    schemaVersion: 1, target: template.target, requestedVersion: nil, version: "2.337.0",
    release: .init(path: "release.json", bytes: 1, sha256: file.sha256),
    runner: .init(path: "runner.tar.gz", bytes: 1, sha256: file.sha256),
    sourceURL: URL(
      string: "https://github.com/actions/runner/releases/download/v2.337.0/runner.tar.gz")!,
    executableMinimumMacOS: [:], installationVerified: false, runtimeVerified: false)
  let recipe = try BaseRecipeAssembly.bind(
    template: template, preparation: preparation, runner: runner,
    formulae: ["node@24", "ruby-build", "rbenv"], prefix: "software")
  #expect(recipe.username == template.username && recipe.target == template.target)
  #expect(recipe.steps[0].files["known-hosts"] == template.steps[0].files["known-hosts"])
  #expect(recipe.steps[0].files["runner"]?.path == "software/runner/runner.tar.gz")
  #expect(recipe.steps[2].formulae == ["node@24", "ruby-build", "rbenv"])
  #expect(recipe.steps[3].files["plan"]?.path == "software/ruby/plan.json")
  #expect(
    try JSON.encode(Array(recipe.steps.suffix(3))) == JSON.encode(Array(template.steps.suffix(3))))
  #expect(throws: MisoError.self) {
    try BaseRecipeAssembly.bind(
      template: template, preparation: preparation, runner: runner, formulae: ["node@24"],
      prefix: "../outside")
  }
  let different = BaseBuildRecipe(
    schemaVersion: 1, target: RestoreProfile.supported[0].release, username: template.username,
    steps: template.steps)
  #expect(throws: MisoError.self) {
    try BaseRecipeAssembly.bind(
      template: different, preparation: preparation, runner: runner, formulae: ["node@24"],
      prefix: "software")
  }
}

@Test @MainActor func baseBuildRejectsBootedMismatchedAndPartialSources() throws {
  let target = MacOSRelease(version: "26.6.2", build: "25G83")
  let manifest: [String: Any] = [
    "construction_vm_started": false, "runtime_verified": false,
    "target": ["version": target.version, "build": target.build],
  ]
  try BasePipeline.requireVanilla(JSONSerialization.data(withJSONObject: manifest), target: target)
  for (key, value) in [
    ("construction_vm_started", true), ("runtime_verified", true), ("base_complete", true),
    ("base_stages", ["base-static"]), ("base_stages", "invalid"),
    ("target", ["version": "15.6.1", "build": "24G90"]),
  ] as [(String, Any)] {
    var invalid = manifest
    invalid[key] = value
    #expect(throws: (any Error).self) {
      try BasePipeline.requireVanilla(
        JSONSerialization.data(withJSONObject: invalid), target: target)
    }
  }
}

@Test func stageWorkspaceRejectsMountedFilesystems() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  try BaseStageWorkspace.requireUnmounted(temporary.url)
  #expect(throws: (any Error).self) {
    try BaseStageWorkspace.requireUnmounted(URL(fileURLWithPath: "/"))
  }
}

@Test func baseBuildCommandNamesSatisfyTheJournalContract() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let journal = try ExecutionJournal(
    output: temporary.url.appendingPathComponent("run"), operation: "test-base-command-names")
  for name in BaseBuildRecipe.Stage.allCases.map(\.operation) + ["base-cleanup"] {
    try journal.run(name, NativeCommand("/bin/echo", arguments: ["accepted"]))
  }
  #expect(journal.record.commands.count == 11)
}

@Test func completedStagePruningPreservesEvidenceAndDoesNotFollowLinks() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let outer = try ExecutionJournal(
    output: temporary.url.appendingPathComponent("build"), operation: "base-build")
  let stage = outer.output.appendingPathComponent("01-static")
  let child = try ExecutionJournal(output: stage, operation: "base-static")
  let volume = try GuestVolume(stage)
  try volume.makeDirectories("bundle", uid: getuid(), gid: getgid())
  try volume.write("bundle/disk.img", data: Data("fixture".utf8), uid: getuid(), gid: getgid())
  try volume.makeDirectories("execution-root/nested", uid: getuid(), gid: getgid())
  let sentinel = temporary.url.appendingPathComponent("preserved")
  try SafeFile.writeNew(Data("keep".utf8), to: sentinel)
  #expect(symlink(sentinel.path, try volume.path("execution-root/link").path) == 0)
  #expect(throws: (any Error).self) {
    try BaseStageWorkspace.prune(stage, image: true, journal: outer)
  }
  #expect(try volume.contains("bundle/disk.img"))
  try child.finish(["accepted": true])
  try BaseStageWorkspace.prune(stage, image: false, journal: outer)
  #expect(try !volume.contains("execution-root"))
  #expect(try volume.contains("bundle/disk.img"))
  #expect(try SafeFile.read(sentinel, limit: 8) == Data("keep".utf8))
  try BaseStageWorkspace.prune(stage, image: true, journal: outer)
  #expect(try !volume.contains("bundle/disk.img"))
  #expect(try volume.contains("journal.json"))
  #expect(try SafeFile.read(sentinel, limit: 8) == Data("keep".utf8))
  #expect(throws: (any Error).self) {
    try BaseStageWorkspace.prune(temporary.url, image: true, journal: outer)
  }
}

@Test func preparedBootstrapBindsParentRecipeStageEvidenceAndDisk() throws {
  let temp = try TemporaryDirectory()
  defer { temp.remove() }
  let folder = temp.url.appendingPathComponent("prepared")
  let output = temp.url.appendingPathComponent("next")
  let cancel = try CancellationToken()
  let journal = try ExecutionJournal(
    output: folder, operation: "base-build-bootstrap", cancellation: cancel)
  let target = MacOSRelease(version: "26.6.1", build: "25G76")
  let recipe = SafeFile.sha256(Data("recipe".utf8))
  let source = ImageBundle.FileRecord(
    path: "manifest.json", bytes: 11, sha256: SafeFile.sha256(Data("parent".utf8)))
  let image = folder.appendingPathComponent(BaseBootstrapCheckpoint.bundle)
  for stage in ["01-static", "02-bootstrap"] {
    let step = folder.appendingPathComponent(stage)
    try SafeFile.makeDirectory(step)
    try SafeFile.makeDirectory(step.appendingPathComponent("bundle"))
    try SafeFile.writeNew(Data("stage".utf8), to: step.appendingPathComponent("journal.json"))
  }
  let inventory = folder.appendingPathComponent("02-bootstrap/bootstrap-payload.json")
  try SafeFile.writeNew(Data("inventory".utf8), to: inventory)
  try SafeFile.writeNew(
    Data("static".utf8), to: folder.appendingPathComponent("01-static/bundle/manifest.json"))
  let files = try ImageBundle.requiredFiles.sorted().map { name in
    let file = image.appendingPathComponent(name)
    try SafeFile.writeNew(Data(name.utf8), to: file)
    return try Artifacts.record(file, relativeTo: image)
  }
  func value(_ input: some Encodable) throws -> JSONValue {
    try JSON.decode(JSONValue.self, from: JSON.encode(input))
  }
  let manifest: [String: JSONValue] = [
    "schema_version": .integer(1), "files": try value(files), "target": try value(target),
    "base_stages": try value(BaseBootstrapCheckpoint.stages),
    "construction_vm_started": .bool(false),
    "runtime_verified": .bool(false), "base_complete": .bool(false),
  ]
  try SafeFile.writeNew(JSON.encode(manifest), to: image.appendingPathComponent("manifest.json"))
  let checkpoint = try BaseBootstrapCheckpoint.record(
    folder: folder, vanilla: source, cancellation: cancel)
  let receipt: [String: JSONValue] = [
    "target": try value(target), "bundle": .string(BaseBootstrapCheckpoint.bundle),
    "recipeSHA256": .string(recipe),
    "files": try value(files), "stages": try value(BaseBootstrapCheckpoint.stages),
    "baseComplete": .bool(false),
    "runtimeVerified": .bool(false), "vmStarted": .bool(false), "checkpoint": try value(checkpoint),
  ]
  try journal.finish(receipt)
  let pin = try SafeFile.sha256(folder.appendingPathComponent("journal.json"))
  func resume(
    _ hash: String, _ parent: ImageBundle.FileRecord, _ recipeHash: String, _ destination: URL
  ) throws -> URL {
    try BaseBootstrapCheckpoint.resume(
      folder: folder, journalSHA256: hash, source: parent, target: target,
      recipeSHA256: recipeHash, output: destination, cancellation: cancel)
  }
  #expect(
    try FileMetadata.inspect(resume(pin, source, recipe, output)).st_ino
      == FileMetadata.inspect(image).st_ino)
  #expect(throws: MisoError.self) { try resume(recipe, source, recipe, output) }
  #expect(throws: MisoError.self) { try resume(pin, files[0], recipe, output) }
  #expect(throws: MisoError.self) { try resume(pin, source, pin, output) }
  #expect(throws: MisoError.self) {
    try resume(pin, source, recipe, folder.appendingPathComponent("next"))
  }
  let disk = image.appendingPathComponent("disk.img")
  try SafeFile.replace(Data("changed".utf8), at: disk)
  #expect(throws: MisoError.self) { try resume(pin, source, recipe, output) }
  try SafeFile.replace(Data("disk.img".utf8), at: disk)
  try SafeFile.replace(Data("changed".utf8), at: inventory)
  #expect(throws: MisoError.self) { try resume(pin, source, recipe, output) }
}
