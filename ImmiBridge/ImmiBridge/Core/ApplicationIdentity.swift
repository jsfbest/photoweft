import Foundation

/// New installations are isolated by their bundle identity. Legacy names are kept
/// only for compatibility with existing state and credentials, never auto-imported.
public enum ImmiBridgeApplicationIdentity {
    public static let defaultBundleIdentifier = "org.photoweft.app"
    public static let defaultIsolatedBundleIdentifier = "org.photoweft.app.testing"
    private static let legacyDataDirectory = "dev.jason.ImmiBridgeSafety"
    public static let legacyBundleIdentifiers = ["dev.jason.ImmiBridgeReadOnly", legacyDataDirectory, "org.immibridge.sync", "org.immibridge.sync.testing"]

    public static func keychainService(bundleIdentifier: String?) -> String {
        guard let identifier = bundleIdentifier, !identifier.isEmpty else {return defaultBundleIdentifier}
        return identifier
    }

    public static var keychainService: String {keychainService(bundleIdentifier:Bundle.main.bundleIdentifier)}

    public static func dataDirectoryName(bundleIdentifier: String?) -> String {
        let identifier = keychainService(bundleIdentifier:bundleIdentifier)
        return ["dev.jason.ImmiBridgeReadOnly",legacyDataDirectory].contains(identifier) ? legacyDataDirectory:identifier
    }

    public static var dataDirectoryName: String {dataDirectoryName(bundleIdentifier:Bundle.main.bundleIdentifier)}

    public static func endpointFile(bundleIdentifier: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let parts = bundleIdentifier.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count >= 2, bundleIdentifier.utf8.count <= 255,
              parts.allSatisfy({!$0.isEmpty && $0.utf8.allSatisfy {byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45
              }}) else {throw ImmiBridgeControlError.invalidArguments("Bundle ID 必须是有效的反向域名标识，不能包含路径。")}
        return home.appendingPathComponent("Library/Containers").appendingPathComponent(bundleIdentifier)
            .appendingPathComponent("Data/Library/Application Support/ImmiBridgeSafety/control-endpoint.json")
    }
}
