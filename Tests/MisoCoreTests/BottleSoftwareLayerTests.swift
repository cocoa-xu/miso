import Darwin
import Foundation
import Testing

@testable import MisoCore

@Test func bottleLayerRequiresIndependentRecipeAndDigest() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let recipe = temporary.url.appendingPathComponent("recipe.json")
  try SafeFile.writeNew(Data("trusted recipe".utf8), to: recipe)
  let hash = try SafeFile.sha256(recipe)
  #expect(try BottleSoftwareLayer.optional(directory: nil, sha256: nil, recipe: nil) == nil)
  #expect(throws: (any Error).self) {
    try BottleSoftwareLayer.optional(directory: temporary.url, sha256: nil, recipe: recipe)
  }
  #expect(throws: (any Error).self) {
    try BottleSoftwareLayer.optional(directory: temporary.url, sha256: hash, recipe: nil)
  }
  let selected = try #require(
    try BottleSoftwareLayer.optional(directory: temporary.url, sha256: hash, recipe: recipe))
  try selected.requireRecipe(hash, target: .init(version: "26.6.1", build: "25G76"))
  try selected.requireRecipe(hash, target: .init(version: "26.6", build: "25G72"))
  #expect(throws: (any Error).self) {
    try selected.requireRecipe(hash, target: .init(version: "26.6.1", build: "25G72"))
  }
  #expect(throws: (any Error).self) {
    try selected.requireRecipe(
      String(repeating: "0", count: 64), target: .init(version: "26.6", build: "25G72"))
  }
}

private func node(_ path: String, _ kind: String, link: String? = nil, bytes: Data? = nil)
  -> BottleLayerNode
{
  BottleLayerNode(
    path: path, kind: kind, uid: 501, gid: 20, mode: 0o755, flags: 0, mtime_ns: 0,
    xattrs: [:], aclSHA256: nil, sha256: bytes.map(SafeFile.sha256), link: link, hardlinkGroup: nil,
    bytes: bytes.map { Int64($0.count) }, linkCount: nil)
}

@Test func bottleLayerChecksScopesLinksAndDirectoryAliases() throws {
  let prefix = BottleLayerPlan.prefix
  #expect(try BottleLayerPlan.allowed(prefix + "/bin"))
  for path in [
    "Users/admin/.ssh/key", "Users/admin/.homebrew/token", prefix + "/Cellar/x/.env",
    prefix + "/.git/credentials",
  ] {
    #expect(try !BottleLayerPlan.allowed(path))
  }
  #expect(throws: (any Error).self) { try BottleLayerPlan.allowed(prefix + "/../etc") }
  let root = node(prefix, "directory")
  let link = node(prefix + "/a", "symlink", link: "b")
  let file = node(prefix + "/b", "file", bytes: Data())
  func tree(_ nodes: [BottleLayerNode]) throws {
    let rows = Dictionary(uniqueKeysWithValues: nodes.map { ($0.path, $0) })
    _ = try BottleLayerPlan(
      before: [:], after: rows, upserts: Set(rows.keys), removals: [], fixtures: [])
  }
  try tree([root, link, file])
  #expect(throws: (any Error).self) {
    try tree([root, link, node(prefix + "/b", "symlink", link: "a")])
  }
  #expect(throws: (any Error).self) {
    try tree([root, link, file, node(prefix + "/a/data", "file", bytes: Data())])
  }
  #expect(throws: (any Error).self) {
    try tree([root, file, node(prefix + "/B", "file", bytes: Data())])
  }
  #expect(throws: (any Error).self) {
    try tree([root, node(prefix + "/e", "symlink", link: "../../private/etc")])
  }
}

private func bottleTar(_ path: String, bytes: Data, link: String = "", type: UInt8 = 48) -> Data {
  var header = tarEntry(path: path, type: type, content: bytes, link: link)
  header.replaceSubrange(108..<115, with: "0000765".utf8)
  header.replaceSubrange(116..<123, with: "0000024".utf8)
  header.replaceSubrange(148..<156, with: "        ".utf8)
  let sum = header.prefix(512).reduce(0) { $0 + Int($1) }
  header.replaceSubrange(148..<156, with: (String(format: "%06o", sum) + "\0 ").utf8)
  return header
}

@Test func bottleLayerPreflightsEveryArchiveMemberBeforeWriting() throws {
  let temporary = try TemporaryDirectory()
  defer { temporary.remove() }
  let root = node(BottleLayerPlan.prefix, "directory")
  let content = Data("approved".utf8)
  let file = node(root.path + "/formula", "file", bytes: content)
  let plan = try BottleLayerPlan(
    before: [root.path: root], after: [root.path: root, file.path: file], upserts: [file.path],
    removals: [], fixtures: [])
  func check(_ body: Data) throws {
    let tar = temporary.url.appendingPathComponent(UUID().uuidString)
    try SafeFile.writeNew(body + Data(repeating: 0, count: 1024), to: tar)
    _ = try plan.validateArchive(tar, cancellation: CancellationToken())
  }
  let member = bottleTar(file.path, bytes: content)
  try check(member)
  #expect(throws: (any Error).self) { try check(member + member) }
  #expect(throws: (any Error).self) {
    try check(bottleTar(file.path, bytes: Data("modified".utf8)))
  }
  #expect(throws: (any Error).self) { try check(bottleTar("../bad", bytes: content)) }
  #expect(throws: (any Error).self) {
    try check(bottleTar(file.path, bytes: Data(), link: "/etc", type: 50))
  }
  #expect(throws: (any Error).self) {
    try check(bottleTar(file.path, bytes: Data(), link: "/etc/passwd", type: 49))
  }
}
