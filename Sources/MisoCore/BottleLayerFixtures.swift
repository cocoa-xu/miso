import CMiso
import Foundation

struct BottleLayerFixtures {
  typealias Member = BottleLayerPlan.Operation.Fixture
  let originals: [String: Member]
  let npmFile: String
  var paths: Set<String> { Set(originals.keys).union([BottleLayerPlan.npmLink]) }

  init(
    selection: HomebrewBottleInputs.Selection, bottles: URL, scratch: URL,
    cancellation: CancellationToken?
  ) throws {
    var verified: [String: Member] = [:]
    let vendorFiles = [
      "cmake": "share/cmake/Templates/Windows/Windows_TemporaryKey.pfx",
      "node@24": "lib/node_modules/npm/.npmrc",
    ]
    for (name, suffix) in vendorFiles {
      guard let payload = selection.payloads.first(where: { $0.formula.name == name }) else {
        throw MisoError.invalid("Missing selected vendor formula")
      }
      let path = name + "/" + payload.formula.kegVersion + "/" + suffix
      let dest = "opt/homebrew/Cellar/" + path
      let input = try GuestVolume(bottles).path(payload.archive.path)
      let copy = scratch.appendingPathComponent(name + "-verified-member.tar.gz")
      try Artifacts.copy(
        input, to: copy, maximumBytes: payload.archive.bytes, cancellation: cancellation)
      defer { try? FileManager.default.removeItem(at: copy) }
      guard try SafeFile.sha256(copy) == payload.archive.sha256,
        payload.archive.sha256 == payload.formula.bottle.sha256
      else { throw MisoError.invalid("Vendor bottle SHA-256 differs") }
      var seconds: Int = 0
      try TarPayload.read(
        copy, cancellation: cancellation, inspectHeader: { seconds = archive_entry_mtime($0) }
      ) { entry, reader in
        guard entry.path == path else { return }
        guard verified[dest] == nil, entry.kind == S_IFREG, entry.hardlink == nil,
          entry.link == nil,
          (0...1 << 20).contains(entry.bytes), name != "node@24" || entry.bytes == 0
        else { throw MisoError.invalid("Invalid selected vendor fixture") }
        var bytes = Data(count: Int(entry.bytes))
        var offset = 0
        while offset < bytes.count {
          let remaining = bytes.count - offset
          let n = bytes.withUnsafeMutableBytes {
            archive_read_data(reader, $0.baseAddress!.advanced(by: offset), remaining)
          }
          guard n > 0 else { throw MisoError.invalid("Truncated vendor member") }
          offset += n
        }
        verified[dest] = Member(
          formula: name, archiveSHA256: payload.archive.sha256, member: path,
          pathSHA256: SafeFile.sha256(Data(dest.utf8)), sha256: SafeFile.sha256(bytes),
          bytes: bytes.count, mode: Int(entry.mode), mtime: seconds)
      }
      guard verified[dest] != nil else {
        throw MisoError.invalid("Selected vendor member is missing")
      }
    }
    guard let npm = verified.first(where: { $0.value.formula == "node@24" })?.key else {
      throw MisoError.invalid("Missing verified npm configuration fixture")
    }
    originals = verified
    npmFile = npm
  }
}
