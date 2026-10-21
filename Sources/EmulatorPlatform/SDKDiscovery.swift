import Foundation
import EmulatorCore

public enum SDKDiscovery {
    /// Find an installed Android SDK without invoking a shell or mutating the
    /// SDK.  A preferred root wins when it contains the required emulator and
    /// platform-tools binaries; otherwise the normal macOS SDK locations are
    /// checked.
    public static func discover(preferredRoot: URL? = nil) -> SDKInstallation? {
        var candidates: [URL] = []
        if let preferredRoot {
            candidates.append(preferredRoot)
        }

        let environment = ProcessInfo.processInfo.environment
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = environment[key], !value.isEmpty {
                candidates.append(URL(fileURLWithPath: value, isDirectory: true))
            }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        candidates.append(home.appendingPathComponent("Library/Android/sdk", isDirectory: true))
        candidates.append(home.appendingPathComponent("Android/Sdk", isDirectory: true))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/share/android-commandlinetools", isDirectory: true))
        candidates.append(URL(fileURLWithPath: "/usr/local/share/android-commandlinetools", isDirectory: true))

        var seen = Set<String>()
        for candidate in candidates {
            let root = canonicalRoot(candidate)
            guard seen.insert(root.path).inserted else { continue }
            if let installation = installation(at: root) {
                return installation
            }
        }
        return nil
    }

    /// Enumerate installed system images.  The result is read-only and is
    /// deliberately limited to complete image directories with metadata and a
    /// kernel; partially downloaded SDK packages are ignored.
    public static func images(in sdk: SDKInstallation) -> [AndroidSystemImage] {
        let root = sdk.root.appendingPathComponent("system-images", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var images: [AndroidSystemImage] = []
        for case let url as URL in enumerator {
            guard url.lastPathComponent == "source.properties",
                  let image = parseImageMetadata(at: url.deletingLastPathComponent(), sdkRoot: sdk.root)
            else { continue }
            images.append(image)
        }

        return images.sorted {
            if $0.apiLevel != $1.apiLevel { return $0.apiLevel > $1.apiLevel }
            if $0.variant != $1.variant { return $0.variant < $1.variant }
            return $0.abi < $1.abi
        }
    }

    private static func installation(at root: URL) -> SDKInstallation? {
        let normalized = canonicalRoot(root)
        let emulator = normalized.appendingPathComponent("emulator/emulator")
        let adb = normalized.appendingPathComponent("platform-tools/adb")
        guard isExecutable(emulator), isExecutable(adb) else { return nil }

        return SDKInstallation(
            root: normalized,
            emulator: emulator,
            adb: adb,
            avdmanager: findTool(named: "avdmanager", under: normalized),
            sdkmanager: findTool(named: "sdkmanager", under: normalized)
        )
    }

    private static func canonicalRoot(_ root: URL) -> URL {
        let expanded = root.standardizedFileURL
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: expanded.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return expanded.deletingLastPathComponent()
        }
        return expanded
    }

    private static func isExecutable(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func findTool(named name: String, under root: URL) -> URL? {
        let directCandidates = [
            root.appendingPathComponent("cmdline-tools/latest/bin/\(name)"),
            root.appendingPathComponent("tools/bin/\(name)"),
            root.appendingPathComponent("tools/\(name)")
        ]
        for candidate in directCandidates where isExecutable(candidate) {
            return candidate
        }

        let cmdlineTools = root.appendingPathComponent("cmdline-tools", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: cmdlineTools,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        return children
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { $0.appendingPathComponent("bin/\(name)") }
            .first(where: isExecutable)
    }

    private static func parseImageMetadata(at directory: URL, sdkRoot: URL) -> AndroidSystemImage? {
        let propertiesURL = directory.appendingPathComponent("source.properties")
        guard let contents = try? String(contentsOf: propertiesURL, encoding: .utf8) else { return nil }
        let properties = parseProperties(contents)

        let requiredFiles = ["kernel-ranchu", "ramdisk.img", "system.img"]
        guard requiredFiles.allSatisfy({ FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) else {
            return nil
        }

        let abi = properties["SystemImage.Abi"] ?? directory.lastPathComponent
        guard abi == "arm64-v8a" else { return nil }

        let abiDirectory = directory
        let variantDirectory = abiDirectory.deletingLastPathComponent()
        let apiDirectory = variantDirectory.deletingLastPathComponent()
        guard apiDirectory.lastPathComponent.hasPrefix("android-") else { return nil }

        let apiString = String(apiDirectory.lastPathComponent.dropFirst("android-".count))
        guard let apiLevel = Int(apiString.split(separator: ".").first ?? "") else { return nil }

        let variant = properties["SystemImage.TagId"] ?? variantDirectory.lastPathComponent
        let package = "system-images;\(apiDirectory.lastPathComponent);\(variant);\(abi)"
        let standardizedDirectory = directory.standardizedFileURL
        guard standardizedDirectory.path.hasPrefix(sdkRoot.standardizedFileURL.path) else { return nil }

        return AndroidSystemImage(
            package: package,
            apiLevel: apiLevel,
            variant: variant,
            abi: abi,
            directory: standardizedDirectory
        )
    }

    private static func parseProperties(_ contents: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in contents.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        return values
    }
}
