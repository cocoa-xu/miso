import Darwin
import Foundation

struct BootedBaseGuest {
  static func supports(plan: MacOSRelease, host: HostInfo) -> Bool {
    let supported = [
      MacOSRelease(version: "26.6", build: "25G72"),
      MacOSRelease(version: "26.6.1", build: "25G76"),
    ]
    return host.architecture == "arm64" && supported.contains(plan)
      && plan == MacOSRelease(version: host.productVersion, build: host.productBuild)
  }

  static func tahoePlan<T: Decodable>(
    _ type: T.Type, url: URL, sha256: String, target: KeyPath<T, MacOSRelease>
  ) throws -> T {
    guard geteuid() == 0 else { throw MisoError.invalid("Run as root inside the guest") }
    try SafeFile.validateSHA256(sha256)
    let bytes = try SafeFile.read(url, limit: 1 << 20)
    guard SafeFile.sha256(bytes) == sha256 else { throw MisoError.invalid("Guest stage plan SHA-256 differs") }
    let plan = try JSON.decode(type, from: bytes)
    let host = try HostInfo.current()
    guard supports(plan: plan[keyPath: target], host: host)
    else { throw MisoError.invalid("Unsupported guest stage target") }
    return plan
  }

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

  func requireSystemProtections() throws {
    for (name, arguments, expected) in [
      ("sip-status", ["status"], "System Integrity Protection status: enabled."),
      ("authenticated-root-status", ["authenticated-root", "status"], "Authenticated Root status: enabled"),
    ] {
      let log = try journal.run(name, NativeCommand("/usr/bin/csrutil", arguments: arguments, environment: ["LC_ALL": "C"]))
      let status = String(decoding: try SafeFile.read(log, limit: 4096), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard status == expected else {
        throw MisoError.invalid("Guest system protection check failed: \(status)")
      }
    }
  }

  func run(
    _ name: String, _ arguments: [String], expectedExitCodes: Set<Int32> = [0],
    sandbox: [String] = ["-p", "(version 1)(allow default)(deny network*)"],
    timeout: TimeInterval = 120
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
      ] + sandbox + arguments, timeout: timeout)
    let log = try journal.run(name, command, expectedExitCodes: expectedExitCodes)
    return String(decoding: try SafeFile.read(log, limit: 64 << 10), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
