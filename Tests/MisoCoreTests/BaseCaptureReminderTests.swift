import Darwin
import Foundation
import Testing

@testable import MisoCore

private let captureExpiry = Date(timeIntervalSince1970: 4_102_444_800)
private let captureTarget = MacOSRelease(version: "26.6.2", build: "25G83")

private func capturePolicy(hash: String = String(repeating: "a", count: 64))
  -> BaseCaptureReminder.Policy
{
  .init(schemaVersion: 1, replaydSHA256: hash, expiresAt: captureExpiry)
}

private func captureVolume(_ temporary: TemporaryDirectory) throws -> GuestVolume {
  try GuestVolume(temporary.url)
}

@Test func goldenGateCaptureReminderRequiresExactReleaseAndImplementation() throws {
  let target = MacOSRelease(version: "27.0", build: "26A428")
  let policy = capturePolicy(
    hash: "471218d0849d6f177bf62036d2d7e2aca89ea4333b7398d9b72d3b1cb3ee1e2b")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) { try capturePolicy().validate(target: target) }
  #expect(throws: (any Error).self) {
    try policy.validate(target: .init(version: "27.0", build: "26A999"))
  }
  #expect(throws: (any Error).self) {
    try policy.validate(target: target, now: captureExpiry)
  }
}

@Test func goldenGatePatchCaptureReminderRequiresItsReviewedBuildAndCode() throws {
  let target = MacOSRelease(version: "27.0.1", build: "26A434")
  let policy = capturePolicy(
    hash: "471218d0849d6f177bf62036d2d7e2aca89ea4333b7398d9b72d3b1cb3ee1e2b")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) { try capturePolicy().validate(target: target) }
  #expect(throws: (any Error).self) {
    try policy.validate(target: .init(version: "27.0.1", build: "26A428"))
  }
  #expect(throws: (any Error).self) { try policy.validate(target: target, now: captureExpiry) }
}

@Test func capturePolicyBindsVersionExpiryAndImplementation() throws {
  let policy = capturePolicy()
  try policy.validate(target: captureTarget, now: captureExpiry.addingTimeInterval(-1))
  for version in ["15.6.1", "27.0"] {
    #expect(throws: (any Error).self) {
      try policy.validate(target: .init(version: version, build: "unknown"))
    }
  }
  #expect(throws: (any Error).self) {
    try policy.validate(target: captureTarget, now: captureExpiry)
  }
  #expect(throws: (any Error).self) {
    try capturePolicy(hash: "invalid").validate(target: captureTarget)
  }
  for invalid in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity)] {
    #expect(throws: (any Error).self) {
      try BaseCaptureReminder.Policy(
        schemaVersion: 1, replaydSHA256: policy.replaydSHA256,
        expiresAt: invalid
      ).validate(target: captureTarget)
    }
  }
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let binary = temporary.url.appendingPathComponent("replayd")
  let bytes = Data("target implementation".utf8)
  try SafeFile.writeNew(bytes, to: binary)
  try capturePolicy(hash: SafeFile.sha256(bytes)).verifyImplementation(binary)
  #expect(throws: (any Error).self) { try policy.verifyImplementation(binary) }
}

@Test func sequoiaCaptureReminderRequiresExactReleaseAndImplementation() throws {
  let target = MacOSRelease(version: "15.6.1", build: "24G90")
  let policy = capturePolicy(
    hash: "3013d862c3b03ba286a0354321170f12abc1d8d07cff496cfcf41e585fc03f6c")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) { try capturePolicy().validate(target: target) }
  for other in [
    MacOSRelease(version: "15.6.1", build: "24G91"),
    MacOSRelease(version: "15.6.2", build: "24G90"),
  ] {
    #expect(throws: (any Error).self) { try policy.validate(target: other) }
  }
  #expect(throws: (any Error).self) {
    try policy.validate(target: target, now: captureExpiry)
  }
}

@Test func captureReminderRequiresGrantAndPreservesExistingState() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let volume = try captureVolume(temporary)
  let policy = capturePolicy()
  let grants = try BaseTCC.grants(
    agent: "opt/homebrew/Cellar/tart-guest-agent/1.0/bin/tart-guest-agent")
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.seed(
      policy, data: volume, home: "Users/test", uid: getuid(), gid: getgid(), grants: [])
  }
  #expect(!(try volume.contains("Users")))
  let path = try BaseCaptureReminder.seed(
    policy, data: volume, home: "Users/test", uid: getuid(), gid: getgid(), grants: grants)
  let url = try volume.path(path)
  try BaseCaptureReminder.verify(url, uid: getuid(), gid: getgid())
  #expect(NSDictionary(dictionary: try volume.plist(path)).isEqual(to: policy.preferences))
  let digest = try SafeFile.sha256(url)
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.seed(
      policy, data: volume, home: "Users/test", uid: getuid(), gid: getgid(), grants: grants)
  }
  #expect(try SafeFile.sha256(url) == digest)
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.verify(url, uid: getuid() + 1, gid: getgid())
  }
  #expect(chmod(url.path, 0o644) == 0)
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.verify(url, uid: getuid(), gid: getgid())
  }
}

@Test func captureReminderRejectsUnsafeDirectoriesAndLinks() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let volume = try captureVolume(temporary)
  let grants = try BaseTCC.grants(
    agent: "opt/homebrew/Cellar/tart-guest-agent/1.0/bin/tart-guest-agent")
  let directory = "Users/test/Library/Group Containers"
  try volume.makeDirectories(directory, uid: getuid(), gid: getgid())
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.seed(
      capturePolicy(), data: volume, home: "Users/test", uid: getuid(), gid: getgid(),
      grants: grants)
  }
  #expect(chmod(try volume.path(directory).path, 0o700) == 0)
  let link = try volume.path(directory + "/group.com.apple.replayd")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: volume.root)
  #expect(throws: (any Error).self) {
    try BaseCaptureReminder.seed(
      capturePolicy(), data: volume, home: "Users/test", uid: getuid(), gid: getgid(),
      grants: grants)
  }
}

@Test(arguments: [("27.2", "26B118"), ("27.2", "26B123"), ("27.2.1", "26B131")])
func goldenGate272CaptureReminderRejectsPreviousImplementation(version: String, build: String) throws {
  let target = MacOSRelease(version: version, build: build)
  let policy = capturePolicy(
    hash: "f23e8496aa88784041616e223504d43dc7162803eb549c474d9f10f959de28a5")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) {
    try capturePolicy(hash: "471218d0849d6f177bf62036d2d7e2aca89ea4333b7398d9b72d3b1cb3ee1e2b")
      .validate(target: target)
  }
  for other in [
    MacOSRelease(version: "27.0.1", build: "26A434"), .init(version: "27.2", build: "26B119"),
    .init(version: "27.2", build: "26B131"), .init(version: "27.2.1", build: "26B123"),
    .init(version: "27.2.1", build: "26B132"),
  ] {
    #expect(throws: (any Error).self) { try policy.validate(target: other) }
  }
}

@Test func goldenGate273CaptureReminderRejectsPreviousAndUnreviewedImplementations() throws {
  let target = MacOSRelease(version: "27.3", build: "26C5035r")
  let policy = capturePolicy(
    hash: "cd97f7440c3d2cf2b91d3131eda1499ec48fa7512686ebbbcc38b7acd976368f")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) {
    try capturePolicy(hash: "f23e8496aa88784041616e223504d43dc7162803eb549c474d9f10f959de28a5")
      .validate(target: target)
  }
  for other in [
    MacOSRelease(version: "27.2", build: "26B123"), .init(version: "27.3", build: "26C5035s"),
  ] {
    #expect(throws: (any Error).self) { try policy.validate(target: other) }
  }
}

@Test func goldenGate273RCCaptureReminderRequiresMatchingImplementation() throws {
  let target = MacOSRelease(version: "27.3", build: "26C60")
  let policy = capturePolicy(
    hash: "08afd711948cadadbb10937c247d5834f02b804dd27adfc95daad61583298ed7")
  try policy.validate(target: target, now: captureExpiry.addingTimeInterval(-1))
  #expect(throws: (any Error).self) {
    try policy.validate(
      target: .init(version: "27.3", build: "26C5035r"), now: captureExpiry.addingTimeInterval(-1))
  }
}
