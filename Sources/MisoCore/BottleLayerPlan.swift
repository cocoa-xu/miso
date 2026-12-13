import CMiso
import Darwin
import Foundation

struct BottleLayerNode: Decodable, Equatable {
  let path, kind: String
  let uid, gid: UInt32
  let mode: UInt16
  let flags: UInt32
  let mtime_ns: Int64
  let xattrs: [String: ImageAttribute]
  let aclSHA256: String?
  let sha256, link, hardlinkGroup: String?
  let bytes: Int64?
  let linkCount: Int?

  struct ImageAttribute: Decodable, Equatable {
    let bytes: Int64
    let sha256: String
  }

  var fileType: UInt16 { kind == "file" ? S_IFREG : kind == "symlink" ? S_IFLNK : S_IFDIR }

  func validate(fixtures: Set<String> = []) throws {
    guard try BottleLayerPlan.allowed(path, fixtures: fixtures),
      ["file", "directory", "symlink"].contains(kind), uid == 501, gid == 20, mode <= 0o777,
      flags == 0, aclSHA256 == nil, xattrs.isEmpty, mtime_ns >= 0,
      (kind == "file") == (sha256 != nil), (kind == "file") == (bytes != nil),
      (kind == "symlink") == (link != nil), (hardlinkGroup == nil) == (linkCount == nil)
    else { throw MisoError.invalid("Unsupported native bottle metadata or path") }
    if let sha256, let bytes {
      try SafeFile.validateSHA256(sha256)
      guard bytes >= 0 && bytes <= 8 << 30 else {
        throw MisoError.invalid("Invalid bottle file size")
      }
    }
    if let group = hardlinkGroup, let links = linkCount {
      guard kind == "file", links > 1, try BottleLayerPlan.allowed(group) else {
        throw MisoError.invalid("Invalid bottle hardlink")
      }
    }
    if let link {
      let dest =
        link.hasPrefix("/")
        ? try SafeFile.relativePath(String(link.dropFirst()))
        : try SafeFile.relativeLink(link, at: path)
      guard
        try BottleLayerPlan.allowed(dest, fixtures: path == BottleLayerPlan.npmLink ? fixtures : [])
      else { throw MisoError.invalid("Bottle symlink leaves the software area") }
    }
  }
}

struct BottleLayerPlan {
  typealias Node = BottleLayerNode
  static let prefix = "opt/homebrew"
  static let trust = "Users/admin/.homebrew"
  static let configs: Set<String> = [
    "opt/homebrew/.git/config", "opt/homebrew/Library/Taps/homebrew/homebrew-core/.git/config",
  ]
  static let npmLink = "opt/homebrew/lib/node_modules/npm/.npmrc"
  let fixturePaths: Set<String>

  let before: [String: Node]
  let after: [String: Node]
  let upserts, removals: Set<String>

  static func restricted(_ part: String) -> Bool {
    let s = part.lowercased()
    return [
      ".git", ".ssh", ".gnupg", ".aws", ".docker", ".npmrc", ".netrc", ".git-credentials", ".env",
      ".codex", ".claude", ".config",
    ].contains(s)
      || s.hasPrefix(".env.")
      || [".keychain-db", ".p12", ".pfx"].contains(where: { s.hasSuffix($0) })
  }

  static func allowed(_ path: String, fixtures: Set<String> = []) throws -> Bool {
    _ = try SafeFile.relativePath(path)
    if configs.contains(path) || fixtures.contains(path) { return true }
    guard !path.split(separator: "/").contains(where: { restricted(String($0)) }) else {
      return false
    }
    return path == prefix || path.hasPrefix(prefix + "/")
      || [trust, trust + "/trust.json", trust + "/trust.json.lock"].contains(path)
  }

  struct Operation: Decodable {
    let op, path: String
    let nativeMetadata, before: Node?
    let source, derivedLinkTo, sourceProofType: String?
    let verifiedBottle: Fixture?
    struct Fixture: Decodable, Equatable {
      let formula, archiveSHA256, member, pathSHA256, sha256: String
      let bytes, mode, mtime: Int
    }
  }

  init(snapshot: URL, fixtures: BottleLayerFixtures, cancellation: CancellationToken?) throws {
    func inventory(_ name: String) throws -> [String: Node] {
      var result: [String: Node] = [:]
      try Self.lines(snapshot.appendingPathComponent(name), Node.self, cancellation: cancellation) {
        row in
        try row.validate()
        guard result.updateValue(row, forKey: row.path) == nil else {
          throw MisoError.invalid("Duplicate bottle inventory path")
        }
      }
      return result
    }
    let before = try inventory("before.jsonl.gz")
    var after = try inventory("after.jsonl.gz")
    for p in Self.configs {
      guard let baseline = before[p], let observed = after[p], baseline.kind == "file",
        observed.kind == "file", baseline.hardlinkGroup == nil
      else { throw MisoError.invalid("Missing original Git configuration") }
      after[p] = baseline
    }
    var seen = Set<String>()
    var upserts = Set<String>()
    var removals = Set<String>()
    try Self.lines(
      snapshot.appendingPathComponent("approved-paths.jsonl.gz"), Operation.self,
      cancellation: cancellation
    ) { op in
      let p = op.path
      guard seen.insert(p).inserted else {
        throw MisoError.invalid("Duplicate approved bottle operation")
      }
      if fixtures.paths.contains(p) {
        guard op.op == "upsert", op.source == "verifiedBottle", before[p] == nil, after[p] == nil,
          let n = op.nativeMetadata, n.path == p, n.hardlinkGroup == nil,
          let source = op.verifiedBottle
        else { throw MisoError.invalid("Invalid derived bottle node") }
        if p == Self.npmLink {
          guard op.sourceProofType == "homebrewPrefixLink", op.derivedLinkTo == fixtures.npmFile,
            source == fixtures.originals[fixtures.npmFile], n.kind == "symlink",
            n.link == "../../../" + String(fixtures.npmFile.dropFirst("opt/homebrew/".count))
          else { throw MisoError.invalid("Unverified vendor prefix link") }
        } else {
          guard op.sourceProofType == "bottleMember", op.derivedLinkTo == nil,
            source == fixtures.originals[p], n.kind == "file", n.sha256 == source.sha256,
            n.bytes == Int64(source.bytes), Int(n.mode) == source.mode & ~0o044,
            source.mtime >= 0, source.mtime <= 9_000_000_000,
            n.mtime_ns == Int64(source.mtime) * 1_000_000_000
          else { throw MisoError.invalid("Unverified original vendor member") }
        }
        try n.validate(fixtures: fixtures.paths)
        after[p] = n
      } else {
        guard op.verifiedBottle == nil, op.source == nil, op.derivedLinkTo == nil,
          op.sourceProofType == nil
        else { throw MisoError.invalid("Unexpected fixture metadata") }
      }
      let old = before[p]
      let new = after[p]
      let wanted = old == new ? "keep-baseline" : new == nil ? "remove" : "upsert"
      guard old != nil || new != nil, op.op == wanted, op.nativeMetadata == new,
        op.before == (new == nil ? old : nil)
      else { throw MisoError.invalid("Operation disagrees with the authenticated software delta") }
      if wanted == "upsert" { upserts.insert(p) }
      if wanted == "remove" { removals.insert(p) }
    }
    guard seen == Set(before.keys).union(after.keys), fixtures.paths.isSubset(of: upserts),
      Set(Self.configs).isDisjoint(with: upserts.union(removals)), !upserts.isEmpty
    else { throw MisoError.invalid("Incomplete qualified bottle inventory") }
    try self.init(
      before: before, after: after, upserts: upserts, removals: removals, fixtures: fixtures.paths)
  }

  init(
    before: [String: Node], after: [String: Node], upserts: Set<String>, removals: Set<String>,
    fixtures: Set<String>
  ) throws {
    for (name, row) in before {
      guard name == row.path else { throw MisoError.invalid("Incorrect baseline path") }
      try row.validate()
    }
    for (name, row) in after {
      guard name == row.path else { throw MisoError.invalid("Incorrect output path") }
      try row.validate(fixtures: fixtures)
    }
    guard upserts == Set(after.keys.filter { before[$0] != after[$0] }),
      removals == Set(before.keys).subtracting(after.keys),
      upserts.union(removals).isDisjoint(with: Self.configs)
    else { throw MisoError.invalid("Incorrect approved bottle changes") }
    try Self.validateTree(before)
    try Self.validateTree(after, fixtures: fixtures)
    fixturePaths = fixtures
    self.before = before
    self.after = after
    self.upserts = upserts
    self.removals = removals
  }

  static func validateLink(_ path: String, in rows: [String: Node], fixtures: Set<String>) throws {
    var parts = path.split(separator: "/").map(String.init)
    var pending = [parts.removeLast()]
    var budget = 40
    while let next = pending.popLast() {
      if next == "." { continue }
      if next == ".." {
        guard !parts.isEmpty, ![prefix, trust].contains(parts.joined(separator: "/")) else {
          throw MisoError.invalid("Bottle symlink leaves its allowed root")
        }
        parts.removeLast()
        continue
      }
      parts.append(next)
      let candidate = parts.joined(separator: "/")
      if let text = rows[candidate]?.link {
        guard budget > 0 else { throw MisoError.invalid("Cyclic bottle symlink") }
        budget -= 1
        if text.hasPrefix("/") {
          guard text.hasPrefix("/" + prefix + "/") || text.hasPrefix("/" + trust + "/") else {
            throw MisoError.invalid("Absolute symlink outside software roots")
          }
          parts.removeAll()
        } else {
          parts.removeLast()
        }
        pending.append(contentsOf: text.split(separator: "/").map(String.init).reversed())
      }
    }
    guard try allowed(parts.joined(separator: "/"), fixtures: path == npmLink ? fixtures : [])
    else { throw MisoError.invalid("Unapproved bottle symlink target") }
  }

  static func validateTree(_ rows: [String: Node], fixtures: Set<String> = []) throws {
    var groups: [String: [Node]] = [:]
    var aliases = Set<String>()
    for row in rows.values {
      let key = row.path.precomposedStringWithCanonicalMapping.folding(
        options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
      guard aliases.insert(key).inserted else { throw MisoError.invalid("Aliased bottle paths") }
      if row.kind == "symlink" { try validateLink(row.path, in: rows, fixtures: fixtures) }
      if !configs.contains(row.path), row.path != prefix, row.path != trust {
        let parent = String(row.path.prefix(upTo: row.path.lastIndex(of: "/")!))
        guard rows[parent]?.kind == "directory" else {
          throw MisoError.invalid("Missing directory or symbolic link in software parent path")
        }
      }
      if let group = row.hardlinkGroup { groups[group, default: []].append(row) }
    }
    for (name, members) in groups {
      guard let anchor = rows[name], anchor.hardlinkGroup == name,
        members.allSatisfy({
          $0.linkCount == members.count && $0.sha256 == anchor.sha256
            && $0.mtime_ns == anchor.mtime_ns && $0.mode == anchor.mode
        })
      else { throw MisoError.invalid("Incomplete bottle hardlink group") }
    }
  }

  static func lines<T: Decodable>(
    _ file: URL, _ type: T.Type, cancellation: CancellationToken?,
    body: (T) throws -> Void
  ) throws {
    let input = try SafeFile.openRegular(file)
    defer { try? input.close() }
    let fd = dup(input.fileDescriptor)
    guard fd >= 0 else { throw MisoError.system("Open compressed inventory", errno) }
    guard let stream = gzdopen(fd, "rb") else {
      close(fd)
      throw MisoError.invalid("Open compressed inventory")
    }
    defer { gzclose(stream) }
    var buf = [UInt8](repeating: 0, count: 65536)
    var pending = Data()
    var count = 0
    var total = 0
    while true {
      try cancellation?.check()
      let n = gzread(stream, &buf, UInt32(buf.count))
      guard n >= 0, total <= (160 << 20) - Int(n) else {
        throw MisoError.invalid("Invalid or excessive software inventory")
      }
      if n == 0 { break }
      total += Int(n)
      for part in buf[..<Int(n)].split(separator: 10, omittingEmptySubsequences: false).dropLast() {
        pending.append(contentsOf: part)
        guard pending.count <= 1 << 20, count < 100_000 else {
          throw MisoError.invalid("Oversized software inventory")
        }
        try body(JSON.decode(T.self, from: pending))
        count += 1
        pending.removeAll(keepingCapacity: true)
      }
      let last = buf[..<Int(n)].lastIndex(of: 10).map { $0 + 1 } ?? 0
      pending.append(contentsOf: buf[last..<Int(n)])
      guard pending.count <= 1 << 20 else {
        throw MisoError.invalid("Oversized software inventory row")
      }
    }
    guard pending.isEmpty, count > 0, gzeof(stream) != 0 else {
      throw MisoError.invalid("Truncated software inventory")
    }
  }
}
