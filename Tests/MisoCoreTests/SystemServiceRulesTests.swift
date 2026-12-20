import Darwin
import Foundation
import Testing

@testable import MisoCore

@Test func serviceRuleSpecificityFallsBackWithoutCombiningActions() throws {
  let rules: [SystemServiceRules.Rule] = [
    .init(scope: .minor(26, 7), action: .services(["minor"])),
    .init(scope: .build(26, 7, 3, "25G342"), action: .services(["build"])),
    .init(scope: .major(26), action: .services(["major"])),
    .init(scope: .patch(26, 7, 3), action: .services(["patch"])),
  ]
  for (version, build, expected) in [
    ("26.7.3", "25G342", "build"), ("26.7.3", "25G343", "patch"),
    ("26.7.4", "25G400", "minor"), ("26.8", "25H10", "major"),
  ] {
    let selected = try SystemServiceRules.select(
      rules, release: .init(version: version, build: build))
    #expect(selected?.action == .services([expected]))
  }
  #expect(
    try SystemServiceRules.select(rules, release: .init(version: "27.0", build: "26A100")) == nil)
  #expect(
    try SystemServiceRules.select(
      [.init(scope: .patch(26, 7, 0), action: .services(["patch"]))],
      release: .init(version: "26.7", build: "25G100"))?.scope == .patch(26, 7, 0))
}

@Test func exactSkipPreventsBroadFallbackAndDuplicateRulesFail() throws {
  let broad = SystemServiceRules.Rule(scope: .major(26), action: .services(["broad"]))
  let blocked = SystemServiceRules.Rule(
    scope: .build(26, 7, 3, "25G342"), action: .skip("Regression awaiting acceptance"))
  let release = MacOSRelease(version: "26.7.3", build: "25G342")
  #expect(try SystemServiceRules.select([broad, blocked], release: release) == blocked)
  #expect(throws: MisoError.self) {
    try SystemServiceRules.select([broad, blocked, blocked], release: release)
  }
  for invalid in [
    MacOSRelease(version: "26.7.3 beta", build: "25G342"),
    MacOSRelease(version: "26.7.3", build: ""),
  ] {
    #expect(throws: MisoError.self) { try SystemServiceRules.select([broad], release: invalid) }
  }
}

@Test func featuresResolveIndependentlyAndExplicitOverridesRemainAvailable() throws {
  var policy = SystemPolicy()
  policy.features = ["desktopWidgets": .disabled, "spotlightUI": .disabled, "wifi": .disabled]
  policy.services = ["com.test.widget": .unchanged, "com.test.explicit": .enabled]
  let resolution = try SystemServiceRules.resolve(
    policy, release: .init(version: "26.7.3", build: "25G342"),
    rules: [
      "desktopWidgets": [
        .init(scope: .minor(26, 7), action: .services(["com.test.widget"], requirePresence: true))
      ],
      "spotlightUI": [
        .init(scope: .major(26), action: .services(["com.test.broad"])),
        .init(scope: .build(26, 7, 3, "25G342"), action: .skip("Not compatible")),
      ],
    ])
  #expect(resolution.services == ["com.test.widget": .unchanged, "com.test.explicit": .enabled])
  #expect(resolution.requiredServices.isEmpty)
  #expect(resolution.matches.first { $0.feature == "desktopWidgets" }?.scope == "minor:26.7")
  #expect(resolution.matches.first { $0.feature == "spotlightUI" }?.status == "skipped")
  #expect(resolution.matches.first { $0.feature == "wifi" }?.status == "unsupported")
  #expect(throws: MisoError.self) { try SystemServiceRules.resolve(policy, release: nil) }
}

@Test func cloudServiceRulesDoNotExtrapolateToUnverifiedBuilds() throws {
  let policy = SystemPolicy.slim
  let current = try SystemServiceRules.resolve(
    policy, release: .init(version: "26.7.3", build: "25G342"))
  #expect(current.services["com.apple.chronod"] == .unchanged)
  #expect(current.services["com.apple.Spotlight"] == .disabled)
  #expect(current.requiredServices.contains("com.apple.airportd"))
  #expect(current.services["com.apple.bluetoothd"] == nil)
  #expect(current.matches.first { $0.feature == "bluetooth" }?.status == "skipped")
  var desktopOptIn = policy
  desktopOptIn.features["desktopWidgets"] = .disabled
  #expect(
    try SystemServiceRules.resolve(
      desktopOptIn, release: .init(version: "26.7.3", build: "25G342")
    ).services["com.apple.chronod"] == .disabled)
  for release in [
    MacOSRelease(version: "26.7.3", build: "25G343"),
    MacOSRelease(version: "26.7.4", build: "25G400"),
    MacOSRelease(version: "27.0", build: "26A100"),
    MacOSRelease(version: "28.0", build: "27A100"),
  ] {
    let resolution = try SystemServiceRules.resolve(policy, release: release)
    #expect(resolution.services["com.apple.chronod"] == nil)
    #expect(resolution.services["com.apple.Spotlight"] == nil)
    #expect(resolution.services["com.apple.bluetoothd"] == nil)
    if release.version == "28.0" { #expect(resolution.services.isEmpty) }
  }
  for label in [
    "com.apple.WindowServer", "com.apple.loginwindow", "com.apple.configd",
    "com.apple.mDNSResponder",
    "com.apple.audio.coreaudiod", "com.apple.corespotlightd", "com.apple.locationd",
    "com.apple.tccd",
    "com.apple.accessibility.axassetsd", "com.apple.dt.Xcode",
    "com.apple.CoreSimulator.CoreSimulatorService",
  ] {
    #expect(current.services[label] == nil)
  }
}

@Test func offlineVersionPolicyUsesGuestMetadataAndFailsBeforeWritingOnDrift() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let systemURL = temporary.url.appendingPathComponent("system")
  let dataURL = temporary.url.appendingPathComponent("data")
  try SafeFile.makeDirectory(systemURL)
  try SafeFile.makeDirectory(dataURL)
  let system = try GuestVolume(systemURL)
  let data = try GuestVolume(dataURL)
  let user = getuid()
  let group = getgid()
  try data.mergePlist(
    "private/var/db/dslocal/nodes/Default/users/admin.plist",
    values: ["uid": [String(user)], "gid": [String(group)], "home": ["/Users/admin"]],
    uid: user, gid: group)
  var policy = SystemPolicy()
  policy.features = ["desktopWidgets": .disabled]
  policy.services = ["com.test.other": .disabled]
  try system.mergePlist(
    "System/Library/LaunchDaemons/other.plist", values: ["Label": "com.test.other"], uid: user,
    gid: group)
  func apply() throws -> OfflineSystemPolicy.Receipt {
    try OfflineSystemPolicy.apply(
      policy, system: system, data: data, account: BaseImageStage.Account("admin", data: data),
      cancellation: nil, systemOwner: (user, group), configureDataSpotlight: { _ in })
  }
  let override = "private/var/db/com.apple.xpc.launchd/disabled.plist"
  #expect(throws: MisoError.self) { try apply() }
  #expect(try !data.contains(override))
  let versionPath = "System/Library/CoreServices/SystemVersion.plist"
  try system.mergePlist(
    versionPath, values: ["ProductVersion": "26.7.3", "ProductBuildVersion": "25G342"], uid: user,
    gid: group)
  #expect(throws: MisoError.self) { try apply() }
  #expect(try !data.contains(override))
  try system.mergePlist(
    "System/Library/LaunchAgents/unrelated-filename.plist",
    values: ["Label": "com.apple.chronod"], uid: user, gid: group)
  let receipt = try apply()
  #expect(receipt.target == MacOSRelease(version: "26.7.3", build: "25G342"))
  #expect(receipt.featureMatches?.first?.scope == "build:26.7.3/25G342")
  #expect(
    try data.plist("private/var/db/com.apple.xpc.launchd/disabled.\(user).plist")[
      "com.apple.chronod"] as? Bool == true)
  let decoded = try JSONDecoder().decode(
    OfflineSystemPolicy.Receipt.self, from: JSON.encode(receipt))
  #expect(decoded.target == receipt.target && decoded.featureMatches == receipt.featureMatches)
  var legacy = try #require(
    JSONSerialization.jsonObject(with: JSON.encode(receipt)) as? [String: Any])
  legacy.removeValue(forKey: "target")
  legacy.removeValue(forKey: "featureMatches")
  let old = try JSONDecoder().decode(
    OfflineSystemPolicy.Receipt.self, from: JSONSerialization.data(withJSONObject: legacy))
  #expect(old.target == nil && old.featureMatches == nil)
  try system.mergePlist(
    versionPath, values: ["ProductBuildVersion": "25G343"], uid: user, gid: group)
  let before = try SafeFile.read(data.path(OfflineSystemPolicy.receiptPath), limit: 1 << 20)
  #expect(throws: MisoError.self) { try apply() }
  #expect(try SafeFile.read(data.path(OfflineSystemPolicy.receiptPath), limit: 1 << 20) == before)
  policy.services["com.apple.chronod"] = .enabled
  let restored = try apply()
  #expect(restored.featureMatches?.first?.status == "unsupported")
  #expect(
    try data.plist("private/var/db/com.apple.xpc.launchd/disabled.\(user).plist")[
      "com.apple.chronod"] as? Bool == false)
}

@Test(arguments: [
  ("27.0", "26A428", "27.0.0"), ("27.0.1", "26A434", "27.0.1"),
  ("27.2", "26B123", "27.2.0"), ("27.3", "26C60", "27.3.0"),
  ("27.4", "26D5036g", "27.4.0"),
])
func goldenGateBuildLeavesTheWidgetControlIntentProviderAvailable(
  version: String, build: String, normalized: String
) throws {
  let policy = SystemPolicy.slim
  let selected = try SystemServiceRules.resolve(
    policy, release: .init(version: version, build: build))
  let fallback = try SystemServiceRules.resolve(
    policy, release: .init(version: version, build: "unqualified"))
  #expect(selected.matches.first { $0.feature == "siri" }?.scope == "build:\(normalized)/\(build)")
  #expect(selected.services["com.apple.siriactionsd"] == nil)
  #expect(fallback.services["com.apple.siriactionsd"] == .disabled)
  #expect(selected.services == fallback.services.filter { $0.key != "com.apple.siriactionsd" })
}
