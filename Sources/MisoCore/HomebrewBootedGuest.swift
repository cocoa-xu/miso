import Darwin
import Foundation

struct HomebrewBootedGuest {
  let bootSession: UUID
  private let journal: ExecutionJournal
  private let username: String

  init(target: MacOSRelease, journal: ExecutionJournal) throws {
    let host = journal.record.host
    guard getuid() != 0, geteuid() == getuid(), host.architecture == "arm64",
      host.productVersion == target.version, host.productBuild == target.build
    else { throw MisoError.invalid("Run as the ordinary user on the target macOS build") }
    func sysctl(_ name: String, _ key: String) throws -> String {
      let file = try journal.run(name, NativeCommand("/usr/sbin/sysctl", arguments: ["-n", key]))
      return String(decoding: try SafeFile.read(file, limit: 4096), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard try sysctl("virtual-machine", "kern.hv_vmm_present") == "1",
      let session = try UUID(uuidString: sysctl("boot-session", "kern.bootsessionuuid"))
    else { throw MisoError.invalid("Expected a booted virtual Mac") }
    self.journal = journal
    username = NSUserName()
    bootSession = session
  }

  func run(_ name: String, _ arguments: [String], readOnly: Bool) throws -> String {
    var environment = [
      "-i", "HOME=\(NSHomeDirectory())", "USER=\(username)", "LOGNAME=\(username)",
      "GIT_OPTIONAL_LOCKS=0",
      "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
    ]
    if readOnly {
      environment += [
        "/usr/bin/sandbox-exec", "-D", "PREFIX=/opt/homebrew", "-D",
        "DATA_PREFIX=/System/Volumes/Data/opt/homebrew", "-p", BaseGuestBootstrap.probeSandbox,
      ]
    }
    let log = try journal.run(
      name, NativeCommand("/usr/bin/env", arguments: environment + arguments, timeout: 600))
    return String(decoding: try SafeFile.read(log, limit: 4 << 20), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func brew(_ name: String, _ arguments: [String], readOnly: Bool) throws -> String {
    try run(name, GuestExecution.brewArguments(arguments, username: username), readOnly: readOnly)
  }
}
