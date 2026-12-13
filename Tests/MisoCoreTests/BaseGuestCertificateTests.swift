import Testing

@testable import MisoCore

@Test func nativeCertificatesPreserveExistingCustomTrust() throws {
  let first = String(repeating: "a", count: 64)
  let second = String(repeating: "b", count: 64)
  try BaseGuestCertificates.validateExisting([first], desired: [first, second])
  #expect(throws: (any Error).self) {
    try BaseGuestCertificates.validateExisting([first, second], desired: [first])
  }
  #expect(throws: (any Error).self) {
    try BaseGuestCertificates.validateExisting([], desired: [first])
  }
}
