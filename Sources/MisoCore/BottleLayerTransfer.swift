import CMiso
import CryptoKit
import Darwin
import Foundation

extension BottleLayerPlan {
  private func observedPaths(
    _ volume: GuestVolume, expected: [String: Node], cancellation: CancellationToken?
  ) throws -> Set<String> {
    var found = Set<String>()
    func walk(_ path: String) throws {
      try cancellation?.check()
      let url = try volume.path(path, allowLeafLink: true)
      var st = stat()
      if lstat(url.path, &st) != 0 {
        guard errno == ENOENT else { throw MisoError.system("Inspect bottle software", errno) }
        return
      }
      guard let want = expected[path], found.insert(path).inserted,
        st.st_mode & S_IFMT == want.fileType
      else { throw MisoError.invalid("Unexpected node in qualified bottle software: \(path)") }
      if want.kind == "directory" {
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
          let child = path + "/" + name
          if Self.restricted(name), !fixturePaths.contains(child) { continue }
          guard try Self.allowed(child, fixtures: fixturePaths) else {
            throw MisoError.invalid("Unapproved bottle path")
          }
          try walk(child)
        }
      }
    }
    for path in [Self.prefix, Self.trust] { try walk(path) }
    for path in Self.configs { try walk(path) }
    return found
  }

  private func validateMetadata(_ url: URL, _ node: Node, _ s: stat) throws {
    let nanos = Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec)
    guard s.st_uid == node.uid, s.st_gid == node.gid, s.st_mode & 0o7777 == node.mode,
      s.st_flags == node.flags, nanos == node.mtime_ns,
      listxattr(url.path, nil, 0, XATTR_NOFOLLOW) == 0
    else {
      throw MisoError.invalid(
        "Bottle ownership, mode, time, flags or attributes differ: \(node.path)")
    }
    if let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) {
      defer { acl_free(UnsafeMutableRawPointer(acl)) }
      var entry: acl_entry_t?
      let rc = acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
      guard rc < 0 ? errno == EINVAL || errno == ENOENT : entry == nil else {
        throw MisoError.invalid("Unexpected bottle ACL")
      }
    } else if errno != ENOENT {
      throw MisoError.system("Inspect bottle ACL", errno)
    }
  }

  func verify(_ data: GuestVolume, after applying: Bool, cancellation: CancellationToken?) throws {
    let expected = applying ? after : before
    guard
      try observedPaths(data, expected: expected, cancellation: cancellation) == Set(expected.keys)
    else { throw MisoError.invalid("Incomplete native bottle tree") }
    var groups: [String: ino_t] = [:]
    for node in expected.values {
      try cancellation?.check()
      let url = try data.path(node.path, allowLeafLink: true)
      let s = try FileMetadata.inspect(url)
      guard s.st_dev == data.device, s.st_mode & S_IFMT == node.fileType else {
        throw MisoError.invalid("Bottle file type changed")
      }
      try validateMetadata(url, node, s)
      switch node.kind {
      case "file":
        guard s.st_nlink == node.linkCount ?? 1, s.st_size == node.bytes else {
          throw MisoError.invalid("Bottle hardlink count or size differs: \(node.path)")
        }
        if let group = node.hardlinkGroup {
          if let id = groups[group], id != s.st_ino {
            throw MisoError.invalid("Bottle hardlink identity differs")
          }
          groups[group] = s.st_ino
        }
      case "symlink":
        guard try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == node.link
        else { throw MisoError.invalid("Bottle link changed") }
      default: break
      }
    }
    for node in expected.values where node.kind == "file" {
      try cancellation?.check()
      guard try SafeFile.sha256(data.path(node.path)) == node.sha256 else {
        throw MisoError.invalid("Bottle file contents differ: \(node.path)")
      }
    }
  }

  private struct Header {
    let uid, gid: Int64
    let time: Int64
    init(_ header: OpaquePointer) throws {
      uid = archive_entry_uid(header)
      gid = archive_entry_gid(header)
      let seconds = archive_entry_mtime(header)
      let nanos = archive_entry_mtime_nsec(header)
      guard (0...9_000_000_000).contains(seconds), (0..<1_000_000_000).contains(nanos) else {
        throw MisoError.invalid("Invalid bottle archive time")
      }
      time = Int64(seconds) * 1_000_000_000 + Int64(nanos)
      var set: UInt = 0
      var clear: UInt = 0
      var macBytes = 0
      archive_entry_fflags(header, &set, &clear)
      guard set == 0, clear == 0, archive_entry_acl_types(header) == 0,
        archive_entry_xattr_count(header) == 0,
        archive_entry_mac_metadata(header, &macBytes) == nil, macBytes == 0,
        let raw = archive_entry_pathname(header), let path = String(validatingCString: raw),
        path != ".", path != "./", !path.hasPrefix("./")
      else { throw MisoError.invalid("Unapproved bottle archive metadata") }
    }
  }

  private func entries(
    _ archive: URL, cancellation: CancellationToken,
    body: (Node, TarPayload.Entry, OpaquePointer) throws -> Void
  ) throws {
    var seen = Set<String>()
    var header: Header?
    try TarPayload.read(
      archive, cancellation: cancellation, inspectHeader: { header = try Header($0) }
    ) { entry, reader in
      guard let h = header, upserts.contains(entry.path), seen.insert(entry.path).inserted,
        let node = after[entry.path], h.uid == node.uid, h.gid == node.gid, h.time == node.mtime_ns,
        entry.kind == node.fileType, entry.mode == node.mode, entry.link == node.link,
        entry.bytes == (entry.hardlink == nil ? (node.bytes ?? 0) : 0)
      else {
        throw MisoError.invalid("Unapproved, duplicate or mismatched archive member: \(entry.path)")
      }
      if let target = entry.hardlink {
        guard target != entry.path, upserts.contains(target), let group = node.hardlinkGroup,
          after[target]?.hardlinkGroup == group, after[target]?.kind == "file"
        else { throw MisoError.invalid("Unapproved archive hardlink") }
      }
      try body(node, entry, reader)
    }
    guard seen == upserts else { throw MisoError.invalid("Incomplete bottle software archive") }
  }

  private static func consumeMember(
    _ reader: OpaquePointer, bytes: Int64, buffer: inout [UInt8],
    cancellation: CancellationToken, body: (Data) throws -> Void
  ) throws {
    var remaining = bytes
    while remaining > 0 {
      try cancellation.check()
      let n = archive_read_data(reader, &buffer, min(buffer.count, Int(remaining)))
      guard n > 0, n <= remaining else { throw MisoError.invalid("Truncated bottle file") }
      try body(Data(buffer.prefix(n)))
      remaining -= Int64(n)
    }
  }

  func validateArchive(_ archive: URL, cancellation: CancellationToken) throws -> [String: String] {
    var anchors = [String: String]()
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    try entries(archive, cancellation: cancellation) { node, entry, reader in
      if node.kind == "file", entry.hardlink == nil {
        var digest = SHA256()
        try Self.consumeMember(
          reader, bytes: entry.bytes, buffer: &buffer, cancellation: cancellation
        ) { digest.update(data: $0) }
        guard SafeFile.hex(digest.finalize()) == node.sha256 else {
          throw MisoError.invalid("Unapproved bottle member contents")
        }
      }
      if let group = node.hardlinkGroup, entry.hardlink == nil {
        guard anchors.updateValue(entry.path, forKey: group) == nil else {
          throw MisoError.invalid("Multiple bottle hardlink anchors")
        }
      }
    }
    return anchors
  }

  func apply(archive: URL, to data: GuestVolume, cancellation: CancellationToken) throws {
    let anchors = try validateArchive(archive, cancellation: cancellation)
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    for p in removals.union(upserts).sorted(by: { $0.count > $1.count }) {
      guard let old = before[p] else { continue }
      if old.kind == "directory", after[p]?.kind == "directory" { continue }
      let file = try data.path(p, allowLeafLink: true)
      guard old.kind == "directory" ? rmdir(file.path) == 0 : unlink(file.path) == 0 else {
        throw MisoError.system("Remove replaced bottle node", errno)
      }
    }
    for p in upserts.sorted(by: { $0.count < $1.count })
    where after[p]?.kind == "directory" && before[p]?.kind != "directory" {
      try SafeFile.makeDirectory(data.path(p), mode: 0o700)
    }
    var links: [String: String] = [:]
    try entries(archive, cancellation: cancellation) { node, entry, reader in
      let url = try data.path(node.path, allowLeafLink: true)
      switch node.kind {
      case "file":
        if entry.hardlink != nil {
          guard let group = node.hardlinkGroup, let anchor = anchors[group] else {
            throw MisoError.invalid("Missing bottle hardlink anchor")
          }
          links[node.path] = anchor
        } else {
          let handle = try SafeFile.create(url)
          defer { try? handle.close() }
          try Self.consumeMember(
            reader, bytes: entry.bytes, buffer: &buffer, cancellation: cancellation
          ) { try handle.write(contentsOf: $0) }
        }
      case "symlink":
        guard let link = node.link, symlink(link, url.path) == 0 else {
          throw MisoError.system("Create bottle symlink", errno)
        }
      default: break
      }
    }
    for (path, anchor) in links {
      guard Darwin.link(try data.path(anchor).path, try data.path(path).path) == 0 else {
        throw MisoError.system("Create bottle hardlink", errno)
      }
    }
    for node in after.values.sorted(by: { $0.path.count > $1.path.count })
    where upserts.contains(node.path) || node.kind == "directory" {
      let url = try data.path(node.path, allowLeafLink: true)
      if upserts.contains(node.path) {
        guard lchown(url.path, node.uid, node.gid) == 0, lchmod(url.path, node.mode) == 0 else {
          throw MisoError.system("Restore bottle ownership or mode", errno)
        }
      }
      let s = try FileMetadata.inspect(url)
      if Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec)
        != node.mtime_ns
      {
        var times = [
          s.st_atimespec,
          timespec(
            tv_sec: Int(node.mtime_ns / 1_000_000_000), tv_nsec: Int(node.mtime_ns % 1_000_000_000)),
        ]
        guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else {
          throw MisoError.system("Restore bottle modification time", errno)
        }
      }
    }
  }
}
