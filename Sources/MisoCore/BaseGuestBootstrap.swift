import Darwin
import Foundation

public enum BaseGuestBootstrap {
  static let probeSandbox = """
    (version 1)
    (allow default)
    (deny network*)
    (deny file-write* (subpath (param "PREFIX")) (subpath (param "DATA_PREFIX")))
    """

  public struct Receipt: Encodable {
    let target: MacOSRelease
    let stagingJournalSHA256: String
    let stagedPayload: BaseBootstrap.StagedPayload
    let bootSession: String
    let homebrewVersion: String
    let portableRubyVersion: String
    let prefix: String
    let execution = "booted-guest"
    let networkDenialVerified = true
    let baseComplete = false
  }

  struct Payload {
    let prefix: URL
    let receipt: BaseBootstrap.StagedPayload
    let entries: [BaseInputArchive.Entry]

    static func load(_ directory: URL, journalSHA256: String, target: MacOSRelease) throws -> Self {
      try SafeFile.validateSHA256(journalSHA256)
      let volume = try GuestVolume(directory)
      let journal = try SafeFile.read(volume.path("journal.json"), limit: 16 << 20)
      guard SafeFile.sha256(journal) == journalSHA256 else {
        throw MisoError.invalid("Unexpected bootstrap staging journal")
      }
      let record = try JSON.decode(ExecutionJournal.Record.self, from: journal)
      guard record.schemaVersion == 1, record.operation == "stage-base-bootstrap",
        record.status == .complete, !record.vmStarted, let result = record.result
      else { throw MisoError.invalid("Bootstrap staging did not complete") }
      let receipt = try JSON.decode(BaseBootstrap.StagedPayload.self, from: JSON.encode(result))
      guard receipt.target == target else {
        throw MisoError.invalid("Bootstrap guest target mismatch")
      }
      try SafeFile.validateSHA256(receipt.archiveSHA256)
      try SafeFile.validateSHA256(receipt.portableRubySHA256)
      let manifest = try SafeFile.read(volume.path("bootstrap-payload.json"), limit: 128 << 20)
      guard SafeFile.sha256(manifest) == receipt.inventorySHA256 else {
        throw MisoError.invalid("Bootstrap inventory differs from the staged receipt")
      }
      let entries = try JSON.decode([BaseInputArchive.Entry].self, from: manifest)
      guard !entries.isEmpty, entries.count == receipt.payloadEntries else {
        throw MisoError.invalid("Bootstrap payload entry count mismatch")
      }
      return Self(
        prefix: try volume.directory("payload/opt/homebrew").url, receipt: receipt, entries: entries
      )
    }
  }

  public static func install(
    staged: URL, stagingJournalSHA256: String, output: URL, username: String,
    cancellation: CancellationToken? = nil
  ) throws -> Receipt {
    guard geteuid() == 0 else {
      throw MisoError.invalid("Run bootstrap installation as root inside the guest")
    }
    let host = try HostInfo.current()
    let target = MacOSRelease(version: host.productVersion, build: host.productBuild)
    guard host.architecture == "arm64" else {
      throw MisoError.invalid("Expected an Apple silicon guest")
    }
    let staged = staged.standardized
    let output = output.standardized
    guard output.path != staged.path, !output.path.hasPrefix(staged.path + "/") else {
      throw MisoError.invalid("Guest evidence must be outside the staged payload")
    }
    let payload = try Payload.load(staged, journalSHA256: stagingJournalSHA256, target: target)
    let ruby = try HomebrewRubyVersion(payload.receipt.portableRubyVersion)
    let journal = try ExecutionJournal(
      output: output, operation: "guest-base-bootstrap", cancellation: cancellation)
    return try journal.perform {
      func text(_ name: String, _ executable: String, _ arguments: [String]) throws -> String {
        let log = try journal.run(
          name, NativeCommand(executable, arguments: arguments, timeout: 120))
        return String(decoding: try SafeFile.read(log, limit: 64 << 10), as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let model = try text("hardware-model", "/usr/sbin/sysctl", ["-n", "hw.model"])
      let virtualized = try text(
        "virtual-machine", "/usr/sbin/sysctl", ["-n", "kern.hv_vmm_present"])
      let session = try text("boot-session", "/usr/sbin/sysctl", ["-n", "kern.bootsessionuuid"])
      guard model.range(of: #"\AVirtualMac[0-9]+,[0-9]+\z"#, options: .regularExpression) != nil,
        virtualized == "1", UUID(uuidString: session) != nil
      else { throw MisoError.invalid("Expected a booted virtual Mac") }
      let data = try GuestVolume(URL(fileURLWithPath: "/System/Volumes/Data"))
      let account = try BaseImageStage.Account(username, data: data)
      let prefix = try publish(
        payload, data: data, uid: account.uid, gid: account.gid, cancellation: journal.cancellation)
      try data.makeDirectories(
        "Users/\(username)/Library/Caches/Homebrew/Logs", uid: account.uid, gid: account.gid)
      func guest(_ name: String, _ arguments: [String]) throws -> String {
        try text(
          name, "/usr/bin/sudo",
          [
            "-n", "-H", "-u", username, "/usr/bin/env", "-i",
            "HOME=/Users/\(username)", "USER=\(username)", "LOGNAME=\(username)",
            "GIT_OPTIONAL_LOCKS=0",
            "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
            "/usr/bin/sandbox-exec", "-D", "PREFIX=/opt/homebrew", "-D", "DATA_PREFIX=\(prefix.path)",
            "-p", probeSandbox,
          ] + arguments)
      }
      let executable = "/opt/homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby"
      let version = try guest("portable-ruby-version", [executable, "-e", "print RUBY_VERSION"])
      let denial = try guest(
        "network-denial",
        [
          executable, "-rsocket", "-e",
          "begin; TCPSocket.new('127.0.0.1', 9); exit 2; rescue Errno::EPERM, Errno::EACCES; puts 'network-denied'; end",
        ])
      let brew = try guest(
        "homebrew-version", GuestExecution.brewArguments(["--version"], username: username))
      let installed = try guest(
        "homebrew-prefix", GuestExecution.brewArguments(["--prefix"], username: username))
      guard version == ruby.runtime else {
        throw MisoError.invalid("Unexpected portable Ruby version: \(version)")
      }
      guard denial == "network-denied" else {
        throw MisoError.invalid("Portable Ruby did not report the expected network denial")
      }
      guard brew.hasPrefix("Homebrew ") else {
        throw MisoError.invalid("Homebrew did not report its version")
      }
      guard installed == "/opt/homebrew" else {
        throw MisoError.invalid("Unexpected Homebrew prefix: \(installed)")
      }
      guard try BaseInputArchive.inventory(prefix, cancellation: journal.cancellation) == payload.entries
      else { throw MisoError.invalid("The guest bootstrap inventory changed during verification") }
      try BaseFileTree.requireOwnership(
        prefix, entries: payload.entries, uid: account.uid, gid: account.gid)
      return Receipt(
        target: target, stagingJournalSHA256: stagingJournalSHA256, stagedPayload: payload.receipt,
        bootSession: session, homebrewVersion: brew, portableRubyVersion: version, prefix: installed
      )
    }
  }

  static func publish(
    _ payload: Payload, data: GuestVolume, uid: uid_t, gid: gid_t, cancellation: CancellationToken?
  ) throws -> URL {
    let prefix = try data.path("opt/homebrew", createParents: true)
    var info = stat()
    guard lstat(prefix.path, &info) == -1, errno == ENOENT else {
      throw MisoError.invalid("Guest Homebrew prefix already exists")
    }
    let parent = prefix.deletingLastPathComponent()
    let workspace = parent.appendingPathComponent(".miso-bootstrap-" + UUID().uuidString)
    try SafeFile.makeDirectory(workspace)
    defer { try? FileManager.default.removeItem(at: workspace) }
    let copy = workspace.appendingPathComponent("homebrew")
    try BaseFileTree.copy(
      payload.prefix, to: copy, entries: payload.entries, uid: uid, gid: gid,
      cancellation: cancellation)
    try BaseFileTree.requireOwnership(copy, entries: payload.entries, uid: uid, gid: gid)
    try cancellation?.check()
    guard renameatx_np(AT_FDCWD, copy.path, AT_FDCWD, prefix.path, UInt32(RENAME_EXCL)) == 0 else {
      throw MisoError.system("Publish the new guest Homebrew prefix", errno)
    }
    return prefix
  }
}
