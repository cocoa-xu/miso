import Darwin
import Foundation

public enum BaseCleanup {
  public struct Plan: Codable {
    let schemaVersion: Int
    let target: MacOSRelease
    let nodeFormula: String
    let pythonFormula: String
    let pythonExecutable: String
    let rubyVersions: [String]
    let certificateBundle: ImageBundle.FileRecord
    let certificateCount: Int

    func validate() throws {
      _ = try RestoreProfile.select(target)
      guard schemaVersion == 1,
        nodeFormula.range(of: #"\Anode(@[0-9]+)?\z"#, options: .regularExpression) != nil,
        pythonFormula.range(of: #"\Apython@3\.[0-9]+\z"#, options: .regularExpression) != nil,
        pythonExecutable == pythonFormula.replacingOccurrences(of: "@", with: ""),
        (1...8).contains(rubyVersions.count), Set(rubyVersions).count == rubyVersions.count,
        certificateBundle.path == BaseCertificates.destination,
        (1...(16 << 20)).contains(certificateBundle.bytes),
        (1...2000).contains(certificateCount)
      else { throw MisoError.invalid("Invalid Base cleanup plan") }
      for version in rubyVersions { _ = try StableVersion(version) }
      try SafeFile.validateSHA256(certificateBundle.sha256)
    }
  }

  public struct Details: Codable {
    let plan: Plan
    let planSHA256: String
    let removedEntries: [String: Int]
    let payloadEntries: Int
    let detachedPayloadVerified: Bool
    let dependencyCheckPassed: Bool
    let linkageCheckPassed: Bool
    let rubyExtensionsVerified: Bool
    let pythonTrustVerified: Bool
  }

  static func plan(
    target: MacOSRelease, ruby: BaseRuby.Plan, packages: BasePackageInputs.Plan,
    ca: BaseCAInputs.Plan, certificates: BaseCertificates.Details
  ) throws -> Plan {
    guard [ruby.target, packages.target, ca.target, certificates.plan.target].allSatisfy({ $0 == target }) else {
      throw MisoError.invalid("Cleanup inputs target different macOS builds")
    }
    let result = Plan(
      schemaVersion: 1, target: target, nodeFormula: packages.nodeFormula,
      pythonFormula: ca.pythonFormula, pythonExecutable: ca.pythonExecutable,
      rubyVersions: ruby.builds.map(\.version), certificateBundle: certificates.bundle,
      certificateCount: certificates.certificateFingerprints.count)
    try result.validate()
    return result
  }

  public static func run(
    source: URL, plan planURL: URL, output: URL, username: String = "admin",
    cancellation: CancellationToken? = nil
  ) throws -> BaseStageReceipt<Details> {
    let planHash = try SafeFile.sha256(planURL)
    let plan = try JSON.read(Plan.self, from: planURL)
    try plan.validate()
    return try BaseImageStage.run(
      source: source, output: output, operation: "base-cleanup", cancellation: cancellation,
      optimizationUsername: username
    ) { bundle, target, journal in
      guard target == plan.target else { throw MisoError.invalid("Cleanup target mismatch") }
      try journal.setMetadata("cleanupPlan", value: plan)
      let image = bundle.appendingPathComponent("disk.img")
      let root = try BaseExecutionView.prepare(image: image, target: target, journal: journal)
      let paths = payloadPaths(username: username)
      let caches = cachePaths(username: username)
      var identity: [UInt32] = []
      var removed: [String: Int] = [:]
      let payload = try GuestExecution.withSession(
        image: image, root: root, username: username, journal: journal
      ) { guest in
        try guest.verifyControls(target: target)
        identity = [guest.account.uid, guest.account.gid]
        let result = try clean(plan, data: guest.data, account: guest.account, journal: journal) {
          name, arguments, capability, timeout, progress in
          try guest.run(name, arguments: arguments, capability: capability, timeout: timeout, progress: progress)
        }
        removed = result.removed
        return result.payload
      }
      try SafeFile.writeNew(
        JSON.encode(payload), to: output.appendingPathComponent("cleanup-payload.json"))
      let audit = try DiskImageSession(image: image, readOnly: true, journal: journal)
      try audit.withAttachment { session in
        let main = try BaseImageStage.mainContainer(session)
        let data = try ImageMounts.mount(
          main.volume(role: "Data"), session: session, journal: journal, name: "cleanup-audit",
          readOnly: true)
        let account = try BaseImageStage.Account(username, data: data)
        guard [account.uid, account.gid] == identity,
          try inventory(data, paths: paths, account: account, journal: journal) == payload
        else { throw MisoError.invalid("Detached cleanup payload differs") }
        for path in caches where try data.contains(path) {
          throw MisoError.invalid("Guest cache remains: \(path)")
        }
        _ = try Artifacts.resolve(plan.certificateBundle, under: data.root)
      }
      guard try SafeFile.sha256(planURL) == planHash else {
        throw MisoError.invalid("Cleanup plan changed")
      }
      return Details(
        plan: plan, planSHA256: planHash, removedEntries: removed,
        payloadEntries: payload.values.reduce(0) { $0 + $1.count },
        detachedPayloadVerified: true, dependencyCheckPassed: true, linkageCheckPassed: true,
        rubyExtensionsVerified: true, pythonTrustVerified: true)
    }
  }

  static func payloadPaths(username: String) -> [String] {
    ["opt/homebrew", "Users/\(username)/.rbenv", "Users/\(username)/actions-runner"]
  }

  static func clean(
    _ plan: Plan, data: GuestVolume, account: BaseImageStage.Account, journal: ExecutionJournal,
    execute: (String, [String], GuestExecution.Capability, TimeInterval, String?) throws -> String
  ) throws -> (removed: [String: Int], payload: [String: [BaseInputArchive.Entry]]) {
    @discardableResult
    func run(_ name: String, arguments: [String], capability: GuestExecution.Capability = .readOnly,
             timeout: TimeInterval = 90, progress: String? = nil) throws -> String {
      try execute(name, arguments, capability, timeout, progress)
    }
    let username = account.username
    let caches = cachePaths(username: username)
    var removed: [String: Int] = [:]
    _ = try Artifacts.resolve(plan.certificateBundle, under: data.root)
    try run(
      "cleanup-brew",
      arguments: GuestExecution.brewArguments(["cleanup", "--prune=all"], username: username),
      capability: .brew, timeout: 300, progress: "Clean Homebrew caches")
    try run(
      "cleanup-npm",
      arguments: [
        "/usr/bin/env", "npm_config_offline=true", "npm_config_update_notifier=false",
        "npm_config_cache=/Users/\(username)/Library/Caches/npm",
        "PATH=/opt/homebrew/opt/\(plan.nodeFormula)/bin:/opt/homebrew/bin:/usr/bin:/bin",
        "/opt/homebrew/opt/\(plan.nodeFormula)/bin/npm", "cache", "clean", "--force",
      ], capability: .base, timeout: 180, progress: "Clean npm cache")
    guard
      try run(
        "cleanup-brew-missing",
        arguments: GuestExecution.brewArguments(["missing"], username: username),
        capability: .brew, timeout: 180, progress: "Check final Homebrew dependencies"
      ).isEmpty
    else { throw MisoError.invalid("Homebrew reports missing dependencies") }
    try run(
      "cleanup-brew-linkage",
      arguments: GuestExecution.brewArguments(["linkage", "--test"], username: username),
      capability: .brew, timeout: 300, progress: "Check final Homebrew library linkage")
    let count = try run(
      "cleanup-python-trust",
      arguments: [
        "/opt/homebrew/opt/\(plan.pythonFormula)/bin/\(plan.pythonExecutable)", "-I", "-c",
        "import ssl; print(ssl.create_default_context().cert_store_stats()['x509_ca'])",
      ])
    guard Int(count) == plan.certificateCount else {
      throw MisoError.invalid("Final CA count differs")
    }
    for version in plan.rubyVersions {
      let actual = try run(
        "cleanup-ruby-extensions",
        arguments: [
          "/Users/\(username)/.rbenv/versions/\(version)/bin/ruby",
          "-ropenssl", "-rpsych", "-rzlib", "-e", "puts RUBY_VERSION",
        ], capability: .ruby)
      guard actual == version else { throw MisoError.invalid("Final Ruby version differs") }
    }
    for path in caches {
      try journal.setMetadata("cleanupPath", value: path)
      var rootOwner: (uid: uid_t, gid: gid_t)?
      if path == "Users/\(username)/base-inputs", try data.contains(path) {
        let info = try FileMetadata.inspect(data.path(path))
        if info.st_uid == 0, info.st_gid == 0, info.st_mode == S_IFDIR | 0o755 {
          guard
            try FileManager.default.contentsOfDirectory(atPath: data.path(path).path)
              == ["git-credential-manager.rb"]
          else {
            throw MisoError.invalid("Unexpected legacy root-owned Base inputs")
          }
          rootOwner = (0, 0)
        }
      }
      removed[path] = try BuildProgress.run("Remove guest cache \(path)") {
        try GuestCleanup.removeDirectory(
          path, volume: data, uid: account.uid, gid: account.gid,
          rootOwner: rootOwner,
          cancellation: journal.cancellation)
      }
    }
    _ = try Artifacts.resolve(plan.certificateBundle, under: data.root)
    return (removed, try inventory(data, paths: payloadPaths(username: username), account: account, journal: journal))
  }

  static func cachePaths(username: String) -> [String] {
    [
      "Users/\(username)/base-inputs", "Users/\(username)/Library/Caches/Homebrew",
      "Users/\(username)/Library/Caches/npm", "Users/\(username)/Library/Caches/dotnet",
      "Users/\(username)/.rbenv/cache", "opt/homebrew/var/ruby-cache",
      "opt/homebrew/var/miso-root-certificates",
    ]
  }

  private static func inventory(
    _ data: GuestVolume, paths: [String], account: BaseImageStage.Account, journal: ExecutionJournal
  ) throws -> [String: [BaseInputArchive.Entry]] {
    try Dictionary(
      uniqueKeysWithValues: paths.map { path in
        let entries = try BaseFileTree.inventory(
          data, path: path, cancellation: journal.cancellation)
        try BaseFileTree.requireOwnership(
          data.path(path), entries: entries, uid: account.uid, gid: account.gid)
        return (path, entries)
      })
  }
}
