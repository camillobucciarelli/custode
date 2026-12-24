import Foundation

/// A pure-Swift password generator for the Credential Provider Extension process.
/// Mirrors PasswordGeneratorService defaults: 16 chars, all character sets.
struct CredentialProviderPasswordGenerator {
  private static let uppercase = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
  private static let lowercase = Array("abcdefghijklmnopqrstuvwxyz")
  private static let digits    = Array("0123456789")
  private static let symbols   = Array("!@#$%^&*()-_=+[]{};:,.<>?")

  func generateDefault() -> String {
    let sets: [[Character]] = [
      CredentialProviderPasswordGenerator.uppercase,
      CredentialProviderPasswordGenerator.lowercase,
      CredentialProviderPasswordGenerator.digits,
      CredentialProviderPasswordGenerator.symbols,
    ]
    return generate(length: 16, sets: sets)
  }

  // The standard library's default generator is cryptographically secure on
  // Apple platforms, has no failure result to check, and picks without modulo bias.
  private func generate(length: Int, sets: [[Character]]) -> String {
    let combined = sets.flatMap { $0 }

    // Guarantee one char from each set, then fill the remaining positions
    var chars = sets.map { $0.randomElement()! }
    for _ in chars.count..<length {
      chars.append(combined.randomElement()!)
    }

    return String(chars.shuffled())
  }
}
