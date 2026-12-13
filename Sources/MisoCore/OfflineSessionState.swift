import Darwin
import Foundation
import Security

enum OfflineSessionState {
  static let databasePath = "Library/Application Support/com.apple.TCC/TCC.db"
  static let loginPath = "System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
  static let tccdPath = "System/Library/PrivateFrameworks/TCC.framework/Support/tccd"

  struct Profile {
    let target: MacOSRelease
    let loginSHA256: String
    let tccdSHA256: String
    let schemaSHA256: String
    let schemaVersion: Int
    let versionNumber: Int
    let buildNumber: Int

    var stamps: [String: Any] {
      [
        "SystemVersionStampAsString": target.version,
        "BuildVersionStampAsString": target.build,
        "SystemVersionStampAsNumber": versionNumber,
        "BuildVersionStampAsNumber": buildNumber,
      ]
    }
  }

  static func profile(for target: MacOSRelease) throws -> Profile? {
    let restore = try RestoreProfile.select(target)
    guard restore.family == .goldenGate else { return nil }
    let implementation: (loginSHA256: String, versionNumber: Int, buildNumber: Int)
    switch target {
    case MacOSRelease(version: "27.0", build: "26A428"):
      implementation = (
        "c5e445044388abe7e8441aef87417884771ae41da64402a8d26c8671d2d131d7",
        452_984_832, 54_539_648
      )
    case MacOSRelease(version: "27.0.1", build: "26A434"):
      implementation = (
        "59aed05e3e14eaaf551aa4cc488205a72867f385c36620f991849687ac68058d",
        452_985_088, 54_539_840
      )
    case MacOSRelease(version: "27.2", build: "26B118"):
      return Profile(
        target: target,
        loginSHA256: "3accb6c493ece176544553e2923d95db735175e94e1acdd453b3bc4f10e9beb3",
        tccdSHA256: "f2e0eb0517fe0e7dde58b20e5064428cd5a9b2f1a1eb330cdd13d6de033fb33d",
        schemaSHA256: "774124470f844eebbf985545941fcf1e055a70a032a948557ee586195a65be38",
        schemaVersion: 37, versionNumber: 453_115_904, buildNumber: 54_595_264)
    case MacOSRelease(version: "27.2", build: "26B123"):
      return Profile(
        target: target,
        loginSHA256: "5253e0d3ee5e5fa6dd228f4f6bb53af5304a785209adcd1bfdd57e70e606b6f7",
        tccdSHA256: "f2e0eb0517fe0e7dde58b20e5064428cd5a9b2f1a1eb330cdd13d6de033fb33d",
        schemaSHA256: "774124470f844eebbf985545941fcf1e055a70a032a948557ee586195a65be38",
        schemaVersion: 37, versionNumber: 453_115_904, buildNumber: 54_595_424)
    case MacOSRelease(version: "27.2.1", build: "26B131"):
      return Profile(
        target: target,
        loginSHA256: "43a3bdab7c80ae9273ae08defd3cf41b8ea3eda114cc5e38ec208fbf156cdbbd",
        tccdSHA256: "f2e0eb0517fe0e7dde58b20e5064428cd5a9b2f1a1eb330cdd13d6de033fb33d",
        schemaSHA256: "774124470f844eebbf985545941fcf1e055a70a032a948557ee586195a65be38",
        schemaVersion: 37, versionNumber: 453_116_160, buildNumber: 54_595_680)
    case MacOSRelease(version: "27.3", build: "26C5035r"):
      return Profile(
        target: target,
        loginSHA256: "ae1db68111c3c9006cc7785e23ac250ecc4ba2cbc3d69a68d97bdad3300723db",
        tccdSHA256: "e189a80adb0e3635527dd30c56fb136a2fe0d70fc4a720c26b263ef112329d6e",
        schemaSHA256: "774124470f844eebbf985545941fcf1e055a70a032a948557ee586195a65be38",
        schemaVersion: 37, versionNumber: 453_181_440, buildNumber: 54_687_090)
    case MacOSRelease(version: "27.3", build: "26C60"):
      return Profile(
        target: target,
        loginSHA256: "9353f497a2449558f065aff2b5c2dc327dd9ca2b484932ade8d4abb800b46eb6",
        tccdSHA256: "35b82170a4d00715ae0489d8e4dcf27052d42fef484189e4839e55cf97314561",
        schemaSHA256: "774124470f844eebbf985545941fcf1e055a70a032a948557ee586195a65be38",
        schemaVersion: 37, versionNumber: 453_181_440, buildNumber: 54_658_944)
    default:
      throw MisoError.unsupported("Session state needs an exact macOS 27 profile")
    }
    return Profile(
      target: target,
      loginSHA256: implementation.loginSHA256,
      tccdSHA256: "51511100c32201166912c7152302f093528344975403b1c663f7247fb95638c0",
      schemaSHA256: "f24d4076c1123e89102defbd09c860f4668147c74609644dc0e06f3be5e6d072",
      schemaVersion: 36, versionNumber: implementation.versionNumber,
      buildNumber: implementation.buildNumber)
  }

  static func screenSharingRequirement(for target: MacOSRelease) throws -> Data? {
    guard try profile(for: target) != nil else { return nil }
    var requirement: SecRequirement?
    let source = "identifier \"com.apple.screensharing.agent\" and anchor apple"
    guard SecRequirementCreateWithString(source as CFString, [], &requirement) == errSecSuccess,
      let requirement
    else { throw MisoError.invalid("Cannot compile the screen-sharing identity") }
    var bytes: CFData?
    guard SecRequirementCopyData(requirement, [], &bytes) == errSecSuccess, let bytes else {
      throw MisoError.invalid("Cannot encode the screen-sharing identity")
    }
    let data = bytes as Data
    guard
      SafeFile.sha256(data)
        == "971e6be9d84d2b10071c4959cbf7cb5a4662bb6a34bf82e772a3c4b2b653c43f"
    else { throw MisoError.invalid("Screen-sharing identity encoding differs") }
    return data
  }

  static func seed(_ url: URL, schema: String, version: Int, requirement: Data) throws {
    for suffix in ["-wal", "-shm", "-journal"] {
      var info = stat()
      guard lstat(url.path + suffix, &info) != 0, errno == ENOENT else {
        throw MisoError.invalid("Session TCC database has an active sidecar")
      }
    }
    if FileManager.default.fileExists(atPath: url.path) {
      let info = try FileMetadata.inspect(url)
      guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
        throw MisoError.invalid("Invalid session TCC database")
      }
    }
    let reference = try SQLiteDatabase()
    try reference.script(schema)
    let database = try SQLiteDatabase(url)
    let schemaQuery = "SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name"
    if try database.rows(schemaQuery).isEmpty { try database.script(schema) }
    guard try database.rows(schemaQuery) == reference.rows(schemaQuery),
      try database.rows("SELECT value FROM admin WHERE key='version'") == [
        [.integer(Int64(version))]
      ]
    else { throw MisoError.invalid("Session TCC schema differs") }
    let query =
      "SELECT * FROM access ORDER BY service,client,client_type,indirect_object_identifier"
    let other = query.replacingOccurrences(
      of: " ORDER BY", with: " WHERE client != 'com.apple.screensharing.agent' ORDER BY")
    let preserved = try database.rows(other)
    let identity = "WHERE client='com.apple.screensharing.agent'"
    let expected: [[SQLiteDatabase.Value]] = [
      [
        .text("kTCCServiceScreenCapture"), .text("com.apple.screensharing.agent"),
        .integer(0), .integer(2), .integer(3), .integer(1), .blob(requirement),
      ]
    ]
    try database.script("BEGIN IMMEDIATE")
    do {
      if try database.rows("SELECT * FROM access " + identity).isEmpty {
        try database.rows(
          "INSERT INTO access (service,client,client_type,auth_value,auth_reason,auth_version,csreq,flags,indirect_object_identifier_type,one_time_reprompt_eligible) VALUES ('kTCCServiceScreenCapture','com.apple.screensharing.agent',0,2,3,1,?,0,0,0)",
          [.blob(requirement)])
      }
      guard
        try database.rows(
          "SELECT service,client,client_type,auth_value,auth_reason,auth_version,csreq FROM access "
            + identity)
          == expected,
        try database.rows(other) == preserved,
        try database.rows("PRAGMA integrity_check") == [[.text("ok")]]
      else { throw MisoError.invalid("Session TCC grant or preservation differs") }
      try database.script("COMMIT")
    } catch {
      try? database.script("ROLLBACK")
      throw error
    }
  }

  static func apply(
    system: GuestVolume, data: GuestVolume, target: MacOSRelease,
    username: String, pregrantScreenRecording: Bool
  ) throws -> [ImageBundle.FileRecord] {
    guard let profile = try profile(for: target) else { return [] }
    let account = try BaseImageStage.Account(username, data: data)
    guard try SafeFile.sha256(system.path(loginPath)) == profile.loginSHA256,
      try SafeFile.sha256(system.path(tccdPath)) == profile.tccdSHA256
    else { throw MisoError.invalid("Target session implementation differs") }
    let path = "Users/\(username)/Library/Preferences/loginwindow.plist"
    guard !(try data.contains(path)) else {
      throw MisoError.invalid("Existing login session state needs an explicit migration")
    }
    let schema = try BaseTCC.schema(
      in: SafeFile.read(system.path(tccdPath), limit: 64 << 20),
      version: profile.schemaVersion, sha256: profile.schemaSHA256)
    try data.mergePlist(
      path, values: profile.stamps, uid: account.uid, gid: account.gid, mode: 0o600)
    guard NSDictionary(dictionary: try data.plist(path)).isEqual(to: profile.stamps) else {
      throw MisoError.invalid("Login session state readback differs")
    }
    var files = [path]
    if pregrantScreenRecording {
      let requirement = try screenSharingRequirement(for: target)!
      let url = try data.path(databasePath, createParents: true)
      try seed(url, schema: schema, version: profile.schemaVersion, requirement: requirement)
      guard chown(url.path, 0, 0) == 0, chmod(url.path, 0o600) == 0 else {
        throw MisoError.system("Set session TCC metadata", errno)
      }
      files.append(databasePath)
    }
    return try files.map { try Artifacts.record(data.path($0), relativeTo: data.root) }
  }
}
