import Darwin
import Foundation

struct BootedBaseGuest {
  let data: GuestVolume
  let account: BaseImageStage.Account
  let bootSession: String
  let journal: ExecutionJournal

  init(username: String, journal: ExecutionJournal) throws {
    guard geteuid() == 0 else { throw MisoError.invalid("Run as root inside the guest") }
    func sysctl(_ name: String, _ key: String) throws -> String {
      let log = try journal.run(name, NativeCommand("/usr/sbin/sysctl", arguments: ["-n", key]))
      return String(decoding: try SafeFile.read(log, limit: 1024), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let model = try sysctl("hardware-model", "hw.model")
    let virtualized = try sysctl("virtual-machine", "kern.hv_vmm_present")
    let session = try sysctl("boot-session", "kern.bootsessionuuid")
    guard model.range(of: #"\AVirtualMac[0-9]+,[0-9]+\z"#, options: .regularExpression) != nil,
      virtualized == "1", UUID(uuidString: session) != nil
    else { throw MisoError.invalid("Expected a booted virtual Mac") }
    data = try GuestVolume(URL(fileURLWithPath: "/System/Volumes/Data"))
    account = try BaseImageStage.Account(username, data: data)
    bootSession = session
    self.journal = journal
  }

  func run(
    _ name: String, _ arguments: [String], expectedExitCodes: Set<Int32> = [0],
    sandbox: [String] = ["-p", "(version 1)(allow default)(deny network*)"]
  ) throws -> String {
    let username = account.username
    let command = try NativeCommand(
      "/usr/bin/sudo",
      arguments: [
        "-n", "-H", "-u", username, "/usr/bin/env", "-i",
        "HOME=/Users/\(username)", "USER=\(username)", "LOGNAME=\(username)",
        "GIT_OPTIONAL_LOCKS=0",
        "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
        "/usr/bin/sandbox-exec",
      ] + sandbox + arguments, timeout: 120)
    let log = try journal.run(name, command, expectedExitCodes: expectedExitCodes)
    return String(decoding: try SafeFile.read(log, limit: 64 << 10), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
