import Darwin
import Foundation

public struct BottleSoftwareLayer: Sendable {
  let directory: URL
  let sha256: String
  static func supported(_ target: MacOSRelease) -> Bool {
    target == MacOSRelease(version: "26.6.1", build: "25G76") || target == MacOSRelease(version: "26.6", build: "25G72")
  }
  let recipe: URL
  static let files: Set<String> = [
    "software.pax", "approval.json", "approved-paths.jsonl.gz", "source-receipt.json",
    "before.jsonl.gz", "after.jsonl.gz",
  ]

  public static func optional(directory: URL?, sha256: String?, recipe: URL?) throws -> Self? {
    if directory == nil && sha256 == nil { return nil }
    guard let directory, let sha256, let recipe else {
      throw MisoError.invalid(
        "A bottle software layer requires its directory, manifest SHA-256 and trusted release recipe"
      )
    }
    try SafeFile.validateSHA256(sha256)
    return Self(directory: directory, sha256: sha256, recipe: recipe)
  }

  var arguments: [String] {
    [
      "--software-layer", directory.path, "--software-layer-sha256", sha256,
      "--software-layer-recipe", recipe.path,
    ]
  }

  func requireRecipe(_ hash: String, target: MacOSRelease) throws {
    guard hash == (try SafeFile.sha256(recipe)), Self.supported(target) else {
      throw MisoError.invalid("Software factory recipe or target differs")
    }
  }

  struct Manifest: Decodable {
    let schemaVersion: Int
    let target: MacOSRelease
    let stage, recipeSHA256, resolutionSHA256, selectionSHA256: String
    let source02ManifestSHA256, source02DiskSHA256, sourceReceiptSHA256: String
    let files: [ImageBundle.FileRecord]
  }

  struct Proof: Codable {
    let manifestSHA256, sourceReceiptSHA256, approvalSHA256, approvedPathsSHA256: String
    let archiveSHA256, beforeSHA256, afterSHA256: String
    let source02ManifestSHA256, source02DiskSHA256, recipeSHA256, selectionSHA256: String
    let verifiedBottles, verifiedPaths: Int
    let factoryPostinstallVerified: Bool
    let targetRuntimeVerified: Bool
  }

  private func stageInputs(
    to snapshot: URL, selection: HomebrewBottleInputs.Selection,
    source: URL, cancellation: CancellationToken
  ) throws -> Manifest {
    let volume = try GuestVolume(directory)
    let bytes = try SafeFile.read(volume.path("layer-manifest.json"), limit: 1 << 20)
    guard SafeFile.sha256(bytes) == sha256 else {
      throw MisoError.invalid("Bottle layer digest differs")
    }
    let m = try JSON.decode(Manifest.self, from: bytes)
    try requireRecipe(m.recipeSHA256, target: m.target)
    let sourceManifest = try GuestVolume(source).path("manifest.json")
    let sourceBundle = try JSON.read(ImageBundle.Manifest.self, from: sourceManifest)
    guard m.schemaVersion == 1, m.stage == "base-bottles", selection.target == m.target,
      m.selectionSHA256 == SafeFile.sha256(try JSON.encode(selection)),
      m.resolutionSHA256 == selection.resolutionSHA256,
      m.source02ManifestSHA256 == (try SafeFile.sha256(sourceManifest)),
      sourceBundle.files.first(where: { $0.path == "disk.img" })?.sha256 == m.source02DiskSHA256,
      m.files.count == Self.files.count, Set(m.files.map(\.path)) == Self.files,
      m.sourceReceiptSHA256 == m.files.first(where: { $0.path == "source-receipt.json" })?.sha256
    else {
      throw MisoError.invalid("Bottle layer does not match the original source or selection")
    }
    try SafeFile.makeDirectory(snapshot)
    try SafeFile.writeNew(bytes, to: snapshot.appendingPathComponent("layer-manifest.json"))
    for file in m.files {
      let limit: UInt64 = file.path == "software.pax" ? 8 << 30 : 128 << 20
      guard file.bytes > 0, file.bytes <= limit else {
        throw MisoError.invalid("Invalid bottle layer file size")
      }
      try Artifacts.copy(
        try volume.path(file.path), to: snapshot.appendingPathComponent(file.path),
        maximumBytes: file.bytes, cancellation: cancellation)
      _ = try Artifacts.resolve(file, under: snapshot, cancellation: cancellation)
    }
    return m
  }

  func install(
    source: URL, output: URL, selection: HomebrewBottleInputs.Selection,
    bottles: URL, names: [String], cancellation: CancellationToken?
  ) throws -> BaseStageReceipt<BaseBottles.Details> {
    try BaseImageStage.run(
      source: source, output: output, operation: "base-bottles", cancellation: cancellation
    ) {
      bundle, target, journal in
      guard Self.supported(target), target == selection.target else {
        throw MisoError.invalid("Invalid layer target")
      }
      let snapshot = output.appendingPathComponent("software-layer")
      defer {
        try? FileManager.default.removeItem(at: snapshot.appendingPathComponent("software.pax"))
      }
      let m = try stageInputs(
        to: snapshot, selection: selection, source: source, cancellation: journal.cancellation)
      let files = Dictionary(uniqueKeysWithValues: m.files.map { ($0.path, $0.sha256) })
      let resolvedRecipe = try JSON.read(BaseBuildRecipe.self, from: recipe)
      try resolvedRecipe.validate()
      guard resolvedRecipe.target == target, resolvedRecipe.username == "admin",
        let step = resolvedRecipe.steps.first(where: { $0.stage == .bottles }),
        step.formulae == names,
        step.files["resolution"]?.sha256 == selection.resolutionSHA256,
        try SafeFile.sha256(recipe) == m.recipeSHA256
      else {
        throw MisoError.invalid(
          "Layer command does not match the independently supplied Base recipe")
      }
      let factory = try BottleLayerFactory.verify(
        snapshot, m, files, names: names, count: selection.payloads.count)
      let fixtures = try BottleLayerFixtures(
        selection: selection, bottles: bottles, scratch: snapshot,
        cancellation: journal.cancellation)
      let plan = try BottleLayerPlan(
        snapshot: snapshot, fixtures: fixtures, cancellation: journal.cancellation)
      let archive = snapshot.appendingPathComponent("software.pax")
      let image = bundle.appendingPathComponent("disk.img")
      var dataID: UUID?
      for readOnly in [false, true] {
        let session = try DiskImageSession(image: image, readOnly: readOnly, journal: journal)
        try session.withAttachment { attachment in
          let container = try BaseImageStage.mainContainer(attachment)
          let volume = try container.volume(role: "Data")
          try BaseBootstrap.requireIndependentDataVolume(volume.identifier)
          let mounts = ImageMountGroup(session: attachment, journal: journal)
          if !readOnly {
            dataID = volume.identifier
            try mounts.withMounted(
              container.volume(role: "System"), name: "layer-system", readOnly: true
            ) {
              try BaseBootstrap.requireOfflineTarget(target, archiveTarget: m.target, system: $0)
            }
          }
          guard volume.identifier == dataID else {
            throw MisoError.invalid("Bottle Data volume changed")
          }
          try mounts.withMounted(
            volume, name: readOnly ? "layer-audit" : "layer-install", readOnly: readOnly
          ) { data in
            let account = try BaseImageStage.Account("admin", data: data)
            var info = statfs()
            guard statfs(data.root.path, &info) == 0,
              info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0,
              (info.f_flags & UInt32(MNT_RDONLY) != 0) == readOnly, account.uid == 501,
              account.gid == 20
            else { throw MisoError.invalid("Invalid bottle Data mount or account") }
            if readOnly {
              try plan.verify(data, after: true, cancellation: journal.cancellation)
            } else {
              try plan.verify(data, after: false, cancellation: journal.cancellation)
              try plan.apply(archive: archive, to: data, cancellation: journal.cancellation)
            }
          }
        }
      }
      try SafeFile.writeNew(
        JSON.encode(selection), to: output.appendingPathComponent("bottles.json"))
      let proof = Proof(
        manifestSHA256: sha256, sourceReceiptSHA256: m.sourceReceiptSHA256,
        approvalSHA256: files["approval.json"]!,
        approvedPathsSHA256: files["approved-paths.jsonl.gz"]!,
        archiveSHA256: files["software.pax"]!, beforeSHA256: files["before.jsonl.gz"]!,
        afterSHA256: files["after.jsonl.gz"]!, source02ManifestSHA256: m.source02ManifestSHA256,
        source02DiskSHA256: m.source02DiskSHA256, recipeSHA256: m.recipeSHA256,
        selectionSHA256: m.selectionSHA256,
        verifiedBottles: factory.verifiedReceipts, verifiedPaths: plan.after.count,
        factoryPostinstallVerified: true, targetRuntimeVerified: false)
      let installed = Dictionary(
        uniqueKeysWithValues: selection.payloads.map { ($0.formula.name, $0.formula.kegVersion) })
      return BaseBottles.Details(
        selection: selection, installed: installed, deferredPostInstall: [],
        payloadEntries: plan.after.count, detachedPayloadVerified: true,
        executionControlsVerified: false,
        lifecycleProbes: nil, coreTrustVerified: nil, softwareFactory: proof)
    }
  }
}

struct BottleLayerFactory: Decodable {
  let scope, qualification, stage: String
  let target: MacOSRelease
  let sourceReceiptSHA256, beforeSHA256, afterSHA256, approvedPathsSHA256: String
  let formulaRoots, verifiedReceipts: Int
  let runtimeAcceptance: Bool
  let postInstall: [String: [String: JSONValue]]

  private struct Receipt: Decodable {
    let target: MacOSRelease
    let kind, stage, phase, source02ManifestSHA256, bootstrapDiskSHA256: String
    let selectionSHA256, resolutionSHA256, recipeSHA256: String
    let factoryStopped, originalSourceUnchanged, guestOwnershipEnabled, formalBaseComplete: Bool
    let installed, guestExit: Int
    let roots: [String]
    let artifacts: [String: String]
  }

  static func verify(
    _ snapshot: URL, _ m: BottleSoftwareLayer.Manifest,
    _ files: [String: String], names: [String], count: Int
  ) throws -> Self {
    let proof = try JSON.read(
      Receipt.self, from: snapshot.appendingPathComponent("source-receipt.json"))
    let a = try JSON.read(Self.self, from: snapshot.appendingPathComponent("approval.json"))
    guard proof.target == m.target, ["application-software-factory", "private-clean-application-software-factory"].contains(proof.kind),
      proof.stage == m.stage, proof.phase == "03-bottles",
      proof.source02ManifestSHA256 == m.source02ManifestSHA256,
      proof.bootstrapDiskSHA256 == m.source02DiskSHA256, proof.selectionSHA256 == m.selectionSHA256,
      proof.resolutionSHA256 == m.resolutionSHA256, proof.recipeSHA256 == m.recipeSHA256,
      proof.factoryStopped,
      proof.originalSourceUnchanged, proof.guestOwnershipEnabled, !proof.formalBaseComplete,
      proof.installed == count, proof.roots == names, proof.guestExit == 0,
      a.scope == "ordinary-software-only",
      a.qualification == "approved-source", a.stage == proof.phase, a.target == m.target,
      a.sourceReceiptSHA256 == m.sourceReceiptSHA256, a.formulaRoots == names.count,
      a.verifiedReceipts == proof.installed,
      a.beforeSHA256 == files["before.jsonl.gz"], a.afterSHA256 == files["after.jsonl.gz"],
      a.beforeSHA256 == proof.artifacts["before.jsonl.gz"],
      a.afterSHA256 == proof.artifacts["after.jsonl.gz"],
      a.approvedPathsSHA256 == files["approved-paths.jsonl.gz"], !a.runtimeAcceptance,
      case .integer(let certificates) = a.postInstall["ca-certificates"]?[
        "validatedPublicCertificates"], certificates > 0,
      a.postInstall["openssl@4"]?["certificateLink"]
        == .string("/opt/homebrew/etc/ca-certificates/cert.pem"),
      a.postInstall["python@3.15"]?["venvTest"] == .bool(true),
      a.postInstall["gcc"]?["compiledAndExecuted"] == .bool(true)
    else { throw MisoError.invalid("Bottle factory evidence or approved software differs") }
    return a
  }
}
