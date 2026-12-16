// Read the entitlements macOS recognises in a signed product, including DER-only signatures.
import Foundation
import Security

func entitlements(of bundle: URL) throws -> [String: Any] {
    var code: SecStaticCode?
    var signing: CFDictionary?
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess,
          let code,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &signing) == errSecSuccess,
          let info = signing as? [String: Any],
          let entries = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    else { throw CocoaError(.fileReadCorruptFile) }
    return entries
}

do {
    let products = try CommandLine.arguments.dropFirst().map { try entitlements(of: URL(fileURLWithPath: $0)) }
    let data = try PropertyListSerialization.data(fromPropertyList: products, format: .xml, options: 0)
    FileHandle.standardOutput.write(data)
} catch {
    FileHandle.standardError.write(Data("Cannot read the signing entitlements from the built products.\n".utf8))
    exit(1)
}
