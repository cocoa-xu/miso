import Darwin
import Foundation
import Testing

@testable import MisoCore

private func fixture(in directory: TemporaryDirectory) throws -> (
  URL, BaseInputArchive.Receipt, Data, Data
) {
  let source = directory.url.appendingPathComponent("source")
  let vendor = source.appendingPathComponent("brew/Library/Homebrew/vendor")
  try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
  try SafeFile.makeDirectory(source.appendingPathComponent("core"))
  try SafeFile.writeNew(Data("formula".utf8), to: source.appendingPathComponent("core/fixture"))
  try SafeFile.writeNew(
    Data("4.0.10\n".utf8), to: vendor.appendingPathComponent("portable-ruby-version"))
  let ruby = Data("not an executable program".utf8)
  let tar =
    tarEntry(path: "portable-ruby/4.0.10/bin/ruby", content: ruby) + Data(repeating: 0, count: 1024)
  try SafeFile.writeNew(tar, to: source.appendingPathComponent("portable-ruby.tar.gz"))
  let identity = #"{"version":"4.0.10","sha256":"\#(SafeFile.sha256(tar))","bytes":\#(tar.count)}"#
  try SafeFile.writeNew(
    Data(identity.utf8), to: source.appendingPathComponent("portable-ruby.json"))
  let target = MacOSRelease(version: "26.6", build: "25G72")
  let spec = BaseInputArchive.Specification(
    schemaVersion: 1, target: target,
    resources: [.init(name: "homebrew-sources", path: "source", origin: nil)])
  let specFile = directory.url.appendingPathComponent("spec.json")
  try SafeFile.writeNew(JSON.encode(spec), to: specFile)
  let archive = directory.url.appendingPathComponent("archive")
  let pinned = try BaseInputArchive.create(specification: specFile, output: archive)
  return (archive, pinned, tar, ruby)
}

@Test func stageVerifiedHomebrewPrefixWithoutRunningGuestTools() throws {
  let directory = try TemporaryDirectory()
  defer { directory.remove() }
  let (archive, pinned, tar, ruby) = try fixture(in: directory)
  let output = directory.url.appendingPathComponent("stage")
  let receipt = try BaseBootstrap.stage(archive: archive, output: output)
  let prefix = output.appendingPathComponent("payload/opt/homebrew")
  let inventory = output.appendingPathComponent("bootstrap-payload.json")
  #expect(receipt.target == pinned.target && receipt.archiveSHA256 == pinned.archiveSHA256)
  #expect(receipt.portableRubySHA256 == SafeFile.sha256(tar))
  #expect(receipt.inventorySHA256 == (try SafeFile.sha256(inventory)))
  #expect(
    try JSON.read([BaseInputArchive.Entry].self, from: inventory)
      == BaseInputArchive.inventory(prefix))
  #expect(
    try Data(
      contentsOf: prefix.appendingPathComponent(
        "Library/Homebrew/vendor/portable-ruby/current/bin/ruby")) == ruby)
  #expect(
    try String(
      contentsOf: prefix.appendingPathComponent("Library/Taps/homebrew/homebrew-core/fixture"),
      encoding: .utf8) == "formula")
  #expect(
    try JSON.read(ExecutionJournal.Record.self, from: output.appendingPathComponent("journal.json"))
      .vmStarted == false)
  #expect(throws: (any Error).self) { try BaseBootstrap.stage(archive: archive, output: output) }
  try SafeFile.replace(
    Data("changed".utf8),
    at: archive.appendingPathComponent("resources/homebrew-sources/core/fixture"))
  let changed = directory.url.appendingPathComponent("changed")
  #expect(throws: (any Error).self) { try BaseBootstrap.stage(archive: archive, output: changed) }
  #expect(!FileManager.default.fileExists(atPath: changed.appendingPathComponent("payload").path))
}

@Test func guestBootstrapPublishesOnlyThePinnedPrefix() throws {
  let directory = try TemporaryDirectory()
  defer { directory.remove() }
  let (archive, _, _, _) = try fixture(in: directory)
  let staged = directory.url.appendingPathComponent("staged")
  let result = try BaseBootstrap.stage(archive: archive, output: staged)
  let pin = try SafeFile.sha256(staged.appendingPathComponent("journal.json"))
  let payload = try BaseGuestBootstrap.Payload.load(
    staged, journalSHA256: pin, target: result.target)
  #expect(throws: MisoError.self) {
    try BaseGuestBootstrap.Payload.load(
      staged, journalSHA256: String(repeating: "1", count: 64), target: result.target)
  }
  #expect(throws: MisoError.self) {
    try BaseGuestBootstrap.Payload.load(
      staged, journalSHA256: pin, target: .init(version: "26.6", build: "25G73"))
  }
  let root = directory.url.appendingPathComponent("data")
  try SafeFile.makeDirectory(root)
  let data = try GuestVolume(root)
  let prefix = try BaseGuestBootstrap.publish(
    payload, data: data, uid: getuid(), gid: getgid(), cancellation: nil)
  #expect(try BaseInputArchive.inventory(prefix) == payload.entries)
  #expect(throws: MisoError.self) {
    try BaseGuestBootstrap.publish(
      payload, data: data, uid: getuid(), gid: getgid(), cancellation: nil)
  }
  let other = directory.url.appendingPathComponent("second-guest")
  try SafeFile.makeDirectory(other)
  try SafeFile.replace(
    Data("changed".utf8),
    at: payload.prefix.appendingPathComponent("Library/Taps/homebrew/homebrew-core/fixture"))
  #expect(throws: MisoError.self) {
    try BaseGuestBootstrap.publish(
      payload, data: GuestVolume(other), uid: getuid(), gid: getgid(), cancellation: nil)
  }
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: other.appendingPathComponent("opt").path)
      .isEmpty)
}

@Test func guestBootstrapProbesCanReadButCannotRefreshGitMetadata() throws {
  let directory = try TemporaryDirectory()
  defer { directory.remove() }
  let prefix = directory.url.appendingPathComponent("homebrew")
  let git = prefix.appendingPathComponent(".git")
  try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
  try Data("pinned".utf8).write(to: git.appendingPathComponent("index"))
  let before = try BaseInputArchive.inventory(prefix)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
  process.arguments = [
    "-D", "PREFIX=\(prefix.path)", "-D", "DATA_PREFIX=\(prefix.resolvingSymlinksInPath().path)",
    "-p", BaseGuestBootstrap.probeSandbox, "/bin/sh", "-ec",
    """
    test "$(cat "$1/.git/index")" = pinned
    if mkdir "$1/.git/describe-cache" 2>/dev/null; then exit 1; fi
    if (echo refreshed >"$1/.git/index") 2>/dev/null; then exit 1; fi
    echo verified >"$2"
    """, "probe", prefix.path, directory.url.appendingPathComponent("result").path,
  ]
  try process.run()
  process.waitUntilExit()
  #expect(process.terminationStatus == 0)
  #expect(try BaseInputArchive.inventory(prefix) == before)
  #expect(try String(contentsOf: directory.url.appendingPathComponent("result"), encoding: .utf8) == "verified\n")
}

@Test func offlineBootstrapRejectsTheBuildersDataVolume() throws {
  let root = URL(fileURLWithPath: "/System/Volumes/Data")
  let values = try root.resourceValues(forKeys: [.volumeUUIDStringKey])
  let host = try #require(values.volumeUUIDString.flatMap(UUID.init(uuidString:)))
  #expect(throws: MisoError.self) { try BaseBootstrap.requireIndependentDataVolume(host) }
  try BaseBootstrap.requireIndependentDataVolume(UUID())
}

@Test(arguments: [
  MacOSRelease(version: "26.6", build: "25G72"),
  MacOSRelease(version: "26.6.1", build: "25G76"),
])
func offlineBootstrapRequiresExactSystemAndArchive(_ target: MacOSRelease) throws {
  #expect(BaseBootstrap.usesOfflineBootstrap(target))
  let directory = try TemporaryDirectory()
  defer { directory.remove() }
  let system = try GuestVolume(directory.url)
  let file = try system.path("System/Library/CoreServices/SystemVersion.plist", createParents: true)
  let plist = try PropertyListSerialization.data(
    fromPropertyList: ["ProductVersion": target.version, "ProductBuildVersion": target.build],
    format: .binary, options: 0)
  try SafeFile.writeNew(plist, to: file)
  try BaseBootstrap.requireOfflineTarget(target, archiveTarget: target, system: system)
  for other in [
    MacOSRelease(version: target.version, build: "25G77"),
    MacOSRelease(version: "26.6.2", build: target.build),
  ] {
    #expect(!BaseBootstrap.usesOfflineBootstrap(other))
    #expect(throws: MisoError.self) {
      try BaseBootstrap.requireOfflineTarget(target, archiveTarget: other, system: system)
    }
    #expect(throws: MisoError.self) {
      try BaseBootstrap.requireOfflineTarget(other, archiveTarget: other, system: system)
    }
  }
}

@Test func detachedBootstrapAuditChecksContentAndOwner() throws {
  let directory = try TemporaryDirectory()
  defer { directory.remove() }
  let (archive, _, _, _) = try fixture(in: directory)
  let staged = directory.url.appendingPathComponent("stage")
  _ = try BaseBootstrap.stage(archive: archive, output: staged)
  let data = try GuestVolume(staged.appendingPathComponent("payload"))
  let inventory = try JSON.read(
    [BaseInputArchive.Entry].self, from: staged.appendingPathComponent("bootstrap-payload.json"))
  try BaseBootstrap.verifyPayload(in: data, entries: inventory, uid: getuid(), gid: getgid())
  #expect(throws: MisoError.self) {
    try BaseBootstrap.verifyPayload(in: data, entries: inventory, uid: getuid() + 1, gid: getgid())
  }
  try SafeFile.replace(
    Data("changed".utf8), at: data.path("opt/homebrew/Library/Taps/homebrew/homebrew-core/fixture"))
  #expect(throws: MisoError.self) {
    try BaseBootstrap.verifyPayload(in: data, entries: inventory, uid: getuid(), gid: getgid())
  }
}

@Test func bootstrapReceiptDistinguishesRuntimeObservationsFromPinnedInputs() throws {
  func fields(_ observed: (brew: String, ruby: String)?) throws -> [String: Any] {
    let receipt = BaseBootstrap.Details(
      archiveSHA256: String(repeating: "a", count: 64), expectedRuby: "4.0.10",
      observed: observed, inputEntries: 4, payloadEntries: 7)
    return try #require(JSONSerialization.jsonObject(with: JSON.encode(receipt)) as? [String: Any])
  }
  let staged = try fields(nil)
  #expect(staged["executionControlsVerified"] as? Bool == false)
  #expect(staged["detachedPayloadVerified"] as? Bool == true)
  #expect(staged["packagesInstalled"] as? Bool == false)
  #expect(staged["expectedPortableRubyVersion"] as? String == "4.0.10")
  #expect(staged["homebrewVersion"] == nil && staged["portableRubyVersion"] == nil)
  let legacy = try fields(("Homebrew 7.1.0", "4.0.10"))
  #expect(legacy["executionControlsVerified"] as? Bool == true)
  #expect(legacy["homebrewVersion"] as? String == "Homebrew 7.1.0")
  #expect(legacy["portableRubyVersion"] as? String == "4.0.10")
  #expect(legacy["expectedPortableRubyVersion"] == nil)
}
