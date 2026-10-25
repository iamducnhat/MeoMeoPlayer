import CryptoKit
import Foundation

/// Evidence that the managed Android guest contains the bounded process-name
/// path required by the GPU0043 host identity override.
///
/// This validator deliberately inspects only the package manifest,
/// guest-provenance record, the small source/artifact inventories, and the
/// exported patch receipt.  It never walks or hashes the Android image.  The
/// normal managed-system loader remains responsible for the complete package
/// inventory and image checks.
enum GuestGPUProcessMetadataCapability {
    static let expectedSchema = "meomeoplayer.gfxstream-process-metadata-patch.v1"
    static let expectedSourceProject = "hardware/google/gfxstream"
    static let expectedSourceRevision = "7e9d595b097b23f5fa5c114088245c819e29a9af"
    static let expectedPatchSHA256 = "6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
    static let expectedPatchScriptSHA256 = "dbbfca4cee8015715cbce946051fc4e7c02444a725592d86bc0af827dc2586a6"
    static let expectedSourceBeforeSHA256 = "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
    static let expectedSourceAfterSHA256 = "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
    static let expectedSourceProjectFile = "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
    static let expectedPatchBasename = "new0010-gfxstream-process-metadata.patch"
    static let expectedPatchScriptBasename = "apply-gfxstream-process-metadata-patch.py"
    static let expectedReportBasename = ".meomeoplayer-gfxstream-process-metadata-patch.json"
    static let expectedReceiptBasename = "meomeoplayer-gfxstream-process-metadata-patch.json"
    static let expectedSourceInventoryPath = "provenance/guest/aosp-source.sha256"
    static let expectedArtifactInventoryPath = "provenance/guest/aosp-artifacts.sha256"
    static let expectedReceiptPath = "provenance/guest/meomeoplayer-gfxstream-process-metadata-patch.json"
    static let expectedImagePath = "system-images/android-36/meomeo/arm64-v8a"
    static let maximumJSONBytes: UInt64 = 4 * 1024 * 1024

    enum ValidationError: Error, LocalizedError, Equatable, Sendable {
        case unavailable(String)
        case missingBinding(String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason):
                return "This GPU profile needs a newer MeoMeo Android system. \(reason) Choose Actual Host GPU or install the updated system."
            case .missingBinding(let reason):
                return "The selected Android system could not be verified for this GPU profile. \(reason) Choose Actual Host GPU or install the updated system."
            }
        }
    }

    struct Evidence: Equatable, Sendable {
        let guestProvenancePath: String
        let receiptPath: String
        let receiptSHA256: String
        let sourceInventoryPath: String
        let artifactInventoryPath: String
        let sourceRevision: String
        /// This is a build/provenance capability result, not runtime proof.
        let runtimeVerified: Bool
    }

    /// Validate the guest process metadata capability without hashing the
    /// image's large system/data/vendor artifacts.  `imageDirectory` is
    /// required for targeted activation so a valid receipt cannot be detached
    /// from the managed image selected for the launch.
    static func validate(packageRoot: URL, imageDirectory: URL?) throws -> Evidence {
        let root = try packageDirectory(packageRoot)
        guard let imageDirectory else {
            throw ValidationError.missingBinding("The managed image binding was not supplied.")
        }
        try validateImageDirectory(imageDirectory, below: root)

        let manifestURL = root.appendingPathComponent(ManagedAndroidSystem.manifestFilename, isDirectory: false)
        let manifest = try readObject(at: manifestURL, label: "managed Android manifest")
        guard manifest["schema"] as? String == ManagedAndroidSystemManifest.currentSchema else {
            throw ValidationError.unavailable("The managed Android manifest is not the reviewed package format.")
        }

        guard let guestRecord = manifest["guest_source_provenance"] as? [String: Any],
              let guestPath = guestRecord["path"] as? String,
              let guestSHA = guestRecord["sha256"] as? String,
              validSHA256(guestSHA) else {
            throw ValidationError.unavailable("The managed package has no bound guest provenance record.")
        }
        try validateRelativePackagePath(guestPath)
        let guestURL = try packageFile(
            guestPath,
            root: root,
            inventory: manifestInventory(manifest),
            label: "guest provenance"
        )
        let guestActualSHA = try sha256(of: guestURL, label: guestPath)
        guard guestActualSHA.caseInsensitiveCompare(guestSHA) == .orderedSame else {
            throw ValidationError.unavailable("The bound guest provenance hash does not match the package inventory.")
        }

        let guest = try readObject(at: guestURL, label: "guest provenance")
        try validateGuestIdentity(guest)

        let sourceBinding = try binding(guest, key: "source_hashes", label: "guest source hashes")
        let artifactBinding = try binding(guest, key: "artifact_hashes", label: "guest artifact hashes")
        let receiptBinding = try binding(guest, key: "gfxstream_process_metadata_report_export", label: "process metadata receipt")

        guard guest["source_hashes_path"] as? String == Self.expectedSourceInventoryPath,
              guest["artifact_hashes_path"] as? String == Self.expectedArtifactInventoryPath,
              sourceBinding.effectivePath == Self.expectedSourceInventoryPath,
              artifactBinding.effectivePath == Self.expectedArtifactInventoryPath,
              receiptBinding.effectivePath == Self.expectedReceiptPath else {
            throw ValidationError.unavailable("The guest inventory bindings do not identify the reviewed process metadata inputs.")
        }

        let inventory = manifestInventory(manifest)
        let sourceURL = try packageFile(Self.expectedSourceInventoryPath, root: root, inventory: inventory, label: "guest source hashes")
        let artifactURL = try packageFile(Self.expectedArtifactInventoryPath, root: root, inventory: inventory, label: "guest artifact hashes")
        let receiptURL = try packageFile(Self.expectedReceiptPath, root: root, inventory: inventory, label: "process metadata receipt")

        let sourceSHA = try sha256(of: sourceURL, label: Self.expectedSourceInventoryPath)
        let artifactSHA = try sha256(of: artifactURL, label: Self.expectedArtifactInventoryPath)
        let receiptSHA = try sha256(of: receiptURL, label: Self.expectedReceiptPath)
        guard sourceSHA == sourceBinding.sha256,
              artifactSHA == artifactBinding.sha256,
              receiptSHA == receiptBinding.sha256,
              guest["source_hashes_sha256"] as? String == sourceSHA,
              guest["artifact_hashes_sha256"] as? String == artifactSHA else {
            throw ValidationError.unavailable("A guest process metadata inventory binding is stale or tampered.")
        }

        let sourceRecords = try parseSourceInventory(at: sourceURL)
        let artifactRecords = try parseArtifactInventory(at: artifactURL)
        try validateGuestProcessFields(guest, receiptSHA256: receiptSHA)
        try validateSourceRecords(sourceRecords, receiptSHA256: receiptSHA)
        guard artifactRecords[Self.expectedReceiptBasename] == receiptSHA else {
            throw ValidationError.unavailable("The guest artifact inventory does not bind the process metadata receipt.")
        }

        let receipt = try readObject(at: receiptURL, label: "process metadata receipt")
        try validateReceipt(receipt, receiptSHA256: receiptSHA, guest: guest)

        return Evidence(
            guestProvenancePath: guestPath,
            receiptPath: Self.expectedReceiptPath,
            receiptSHA256: receiptSHA,
            sourceInventoryPath: Self.expectedSourceInventoryPath,
            artifactInventoryPath: Self.expectedArtifactInventoryPath,
            sourceRevision: Self.expectedSourceRevision,
            runtimeVerified: false
        )
    }

    private struct Binding {
        let effectivePath: String
        let recordedPath: String
        let sha256: String
    }

    private struct InventoryFile {
        let kind: String
        let size: UInt64
        let sha256: String
    }

    private static func packageDirectory(_ input: URL) throws -> URL {
        let root = input.standardizedFileURL
        guard isDirectory(root), !isSymlink(root) else {
            throw ValidationError.unavailable("The managed Android package root is missing or is a symlink.")
        }
        return root.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func validateImageDirectory(_ input: URL, below root: URL) throws {
        let image = input.standardizedFileURL
        guard isDirectory(image), !isSymlink(image) else {
            throw ValidationError.unavailable("The selected managed Android image directory is missing or is a symlink.")
        }
        let resolvedImage = image.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(resolvedImage, root: root),
              relativePath(resolvedImage, from: root) == expectedImagePath else {
            throw ValidationError.unavailable("The selected Android image is not the reviewed managed image.")
        }
    }

    private static func validateGuestIdentity(_ guest: [String: Any]) throws {
        guard guest["schema"] as? String == ManagedAndroidSystem.guestProvenanceSchema,
              guest["product"] as? String == ManagedAndroidSystem.product,
              guest["product_id"] as? String == ManagedAndroidSystem.productID,
              guest["variant"] as? String == ManagedAndroidSystem.variant,
              guest["abi"] as? String == ManagedAndroidSystem.abi,
              guest["api_level"] as? Int == ManagedAndroidSystem.apiLevel,
              guest["source_tag"] as? String == "android-16.0.0_r4",
              guest["input_bindings"] is [String: Any] else {
            throw ValidationError.unavailable("The guest provenance identity is incompatible with the reviewed Android image.")
        }
    }

    private static func validateGuestProcessFields(_ guest: [String: Any], receiptSHA256: String) throws {
        let status = guest["gfxstream_process_metadata_status"] as? String
        guard status == "applied" || status == "already_applied" else {
            throw ValidationError.unavailable("The guest process metadata patch is not recorded as applied.")
        }
        guard guest["gfxstream_process_metadata_patch_script_sha256"] as? String == expectedPatchScriptSHA256,
              guest["gfxstream_process_metadata_patch_sha256"] as? String == expectedPatchSHA256,
              guest["gfxstream_process_metadata_source_revision"] as? String == expectedSourceRevision,
              guest["gfxstream_process_metadata_source_sha256"] as? String == expectedSourceAfterSHA256,
              guest["gfxstream_process_metadata_report_sha256"] as? String == receiptSHA256,
              guest["gfxstream_process_metadata_report_export_sha256"] as? String == receiptSHA256,
              guest["gfxstream_process_metadata_runtime_verified"] as? String == "false" else {
            throw ValidationError.unavailable("The guest process metadata provenance is incomplete or incompatible with the reviewed patch.")
        }
        _ = try requireRecordedPath(
            guest["gfxstream_process_metadata_patch_script"],
            basename: expectedPatchScriptBasename,
            label: "guest process metadata helper"
        )
        _ = try requireRecordedPath(
            guest["gfxstream_process_metadata_patch"],
            basename: expectedPatchBasename,
            label: "guest process metadata patch"
        )
        _ = try requireRecordedPath(
            guest["gfxstream_process_metadata_report"],
            basename: expectedReportBasename,
            label: "guest process metadata report"
        )
        let exportPath = try requireRecordedPath(
            guest["gfxstream_process_metadata_report_export"],
            basename: expectedReceiptBasename,
            label: "guest process metadata exported receipt"
        )
        let bindings = try requireBindings(guest)
        guard bindings["gfxstream_process_metadata_report_export"]?.recordedPath == exportPath else {
            throw ValidationError.unavailable("The guest receipt binding does not match its recorded export path.")
        }
    }

    private static func validateSourceRecords(_ records: [String: String], receiptSHA256: String) throws {
        let expected: [String: String] = [
            "gfxstream-process-metadata-patch": expectedPatchSHA256,
            "gfxstream-process-metadata-patch-script": expectedPatchScriptSHA256,
            "gfxstream-process-metadata-report": receiptSHA256,
            "gfxstream-process-metadata-report-export": receiptSHA256,
        ]
        for (role, digest) in expected {
            guard records[role] == digest else {
                throw ValidationError.unavailable("The guest source inventory does not match the reviewed \(role) input.")
            }
        }
    }

    private static func validateReceipt(_ receipt: [String: Any], receiptSHA256: String, guest: [String: Any]) throws {
        let expectedKeys: Set<String> = [
            "schema", "status", "patch", "source_project", "source_revision",
            "expected_source_revision", "source_revision_match", "changed_files",
            "metadata", "verification",
        ]
        guard Set(receipt.keys) == expectedKeys,
              receipt["schema"] as? String == expectedSchema,
              let status = receipt["status"] as? String,
              status == (guest["gfxstream_process_metadata_status"] as? String),
              receipt["source_project"] as? String == expectedSourceProject,
              receipt["source_revision"] as? String == expectedSourceRevision,
              receipt["expected_source_revision"] as? String == expectedSourceRevision,
              receipt["source_revision_match"] as? Bool == true else {
            throw ValidationError.unavailable("The guest process metadata receipt has an incompatible schema or source revision.")
        }
        guard let patch = receipt["patch"] as? [String: Any],
              Set(patch.keys) == ["path", "sha256"],
              patch["sha256"] as? String == expectedPatchSHA256 else {
            throw ValidationError.unavailable("The guest process metadata receipt does not bind the reviewed patch.")
        }
        _ = try requireRecordedPath(patch["path"], basename: expectedPatchBasename, label: "process metadata receipt patch")
        guard jsonEquivalent(
            receipt["changed_files"],
            [[
                "path": expectedSourceProjectFile,
                "before_sha256": expectedSourceBeforeSHA256,
                "after_sha256": expectedSourceAfterSHA256,
            ]]
        ),
        jsonEquivalent(
            receipt["metadata"],
            [
                "key": "process_name",
                "source": "gfxstream::guest::getProcessName()",
                "max_utf8_bytes": 255,
                "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
                "packet_order": "after_rcSetPuid_before_first_GL_string_query",
                "puid_zero_remains_failure_sentinel": true,
                "vulkan_device_name_override": false,
            ]
        ),
        jsonEquivalent(
            receipt["verification"],
            [
                "source_sha256": expectedSourceAfterSHA256,
                "structural_checks": "passed",
                "runtime_verified": false,
            ]
        ) else {
            throw ValidationError.unavailable("The guest process metadata receipt does not match the reviewed source boundary.")
        }
        guard status == "applied" || status == "already_applied" else {
            throw ValidationError.unavailable("The guest process metadata receipt does not report an applied patch.")
        }
        _ = receiptSHA256
    }

    private static func requireBindings(_ guest: [String: Any]) throws -> [String: Binding] {
        guard let raw = guest["input_bindings"] as? [String: Any] else {
            throw ValidationError.unavailable("The guest provenance has no bound input inventory.")
        }
        var result: [String: Binding] = [:]
        for key in ["source_hashes", "artifact_hashes", "gfxstream_process_metadata_report_export"] {
            guard let item = raw[key] as? [String: Any],
                  let effective = item["effective_path"] as? String,
                  let recorded = item["recorded_path"] as? String,
                  let digest = item["sha256"] as? String,
                  validSHA256(digest) else {
            throw ValidationError.unavailable("The guest provenance input binding \(key) is missing or malformed.")
            }
            try validateRelativePackagePath(effective)
            guard let producerBasename = producerBasenames[key] else {
                throw ValidationError.unavailable("The guest provenance input binding is unsupported.")
            }
            _ = try requireRecordedPath(recorded, basename: producerBasename, label: "guest input binding")
            result[key] = Binding(effectivePath: effective, recordedPath: recorded, sha256: digest.lowercased())
        }
        return result
    }

    private static func binding(_ guest: [String: Any], key: String, label: String) throws -> Binding {
        let bindings = try requireBindings(guest)
        guard let value = bindings[key] else {
            throw ValidationError.unavailable("\(label) binding is missing.")
        }
        return value
    }

    private static func manifestInventory(_ manifest: [String: Any]) -> [String: InventoryFile] {
        guard let raw = manifest["files"] as? [[String: Any]] else { return [:] }
        var result: [String: InventoryFile] = [:]
        for item in raw {
            guard let path = item["path"] as? String,
                  let kind = item["kind"] as? String,
                  let number = item["size"] as? NSNumber,
                  let digest = item["sha256"] as? String,
                  validSHA256(digest) else { continue }
            result[path] = InventoryFile(kind: kind, size: number.uint64Value, sha256: digest.lowercased())
        }
        return result
    }

    private static func packageFile(
        _ relativePath: String,
        root: URL,
        inventory: [String: InventoryFile],
        label: String
    ) throws -> URL {
        try validateRelativePackagePath(relativePath)
        guard let entry = inventory[relativePath], entry.kind == "regular" else {
            throw ValidationError.unavailable("The \(label) is not a regular file bound by the managed inventory.")
        }
        let url = root.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        guard isRegularFile(url), !isSymlink(url), isWithin(url, root: root) else {
            throw ValidationError.unavailable("The \(label) is missing or escapes the managed package.")
        }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size == entry.size else {
                throw ValidationError.unavailable("The \(label) size does not match the managed inventory.")
            }
            let actual = try sha256(of: url, label: relativePath)
            guard actual == entry.sha256 else {
                throw ValidationError.unavailable("The \(label) hash does not match the managed inventory.")
            }
        } catch let error as ValidationError {
            throw error
        } catch {
            throw ValidationError.unavailable("The \(label) could not be read from the managed package.")
        }
        return url
    }

    private static func parseSourceInventory(at url: URL) throws -> [String: String] {
        let text = try readText(at: url, label: "guest source hashes")
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            // The packager emits two-space columns.  Split every whitespace
            // column rather than retaining the separator at the start of the
            // max-split remainder; the recorded path is then validated as the
            // exact token that was exported.
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 3 else {
                throw ValidationError.unavailable("The guest source inventory has a malformed record.")
            }
            let role = String(parts[0])
            let digest = String(parts[1]).lowercased()
            let recorded = String(parts[2])
            guard validSHA256(digest) else {
                throw ValidationError.unavailable("The guest source inventory has a malformed record.")
            }
            guard result[role] == nil else {
                throw ValidationError.unavailable("The guest source inventory contains a duplicate \(role) record.")
            }
            // A real managed guest inventory also carries the other
            // packager-owned source rows.  This capability is deliberately
            // scoped to the four process-metadata roles; retain and parse
            // unrelated rows without making this small validator duplicate
            // the full package validator.  The four bound rows still get the
            // exact reviewed suffix checks below.
            if suffixesForSourceRole[role] != nil {
                try validateSourceRecordPath(role: role, path: recorded)
            } else {
                try validateGenericSourceRecordPath(recorded)
            }
            result[role] = digest
        }
        return result
    }

    private static func parseArtifactInventory(at url: URL) throws -> [String: String] {
        let text = try readText(at: url, label: "guest artifact hashes")
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else {
                throw ValidationError.unavailable("The guest artifact inventory has a malformed or duplicate record.")
            }
            let digest = String(parts[0]).lowercased()
            let recordedName = String(parts[1])
            let name = URL(fileURLWithPath: recordedName).lastPathComponent
            guard validSHA256(digest), !name.isEmpty, result[name] == nil else {
                throw ValidationError.unavailable("The guest artifact inventory has a malformed or duplicate record.")
            }
            result[name] = digest
        }
        return result
    }

    private static func validateSourceRecordPath(role: String, path: String) throws {
        guard let suffix = suffixesForSourceRole[role] else {
            throw ValidationError.unavailable("The guest source inventory contains an unsupported process metadata role.")
        }
        guard !path.isEmpty,
              !path.contains("\0"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }),
              path == suffix || path.hasSuffix("/" + suffix) else {
            throw ValidationError.unavailable("The guest source inventory path for \(role) is incompatible with the reviewed packager contract.")
        }
    }

    private static let suffixesForSourceRole: [String: String] = [
        "gfxstream-process-metadata-patch": "GuestOS/patches/new0010-gfxstream-process-metadata.patch",
        "gfxstream-process-metadata-patch-script": "GuestOS/patches/apply-gfxstream-process-metadata-patch.py",
        "gfxstream-process-metadata-report": ".meomeoplayer-gfxstream-process-metadata-patch.json",
        "gfxstream-process-metadata-report-export": expectedReceiptBasename,
    ]

    // The packager may rename producer-side inventory exports while the
    // managed package keeps stable effective paths. Bind the accepted
    // producer basename to the semantic input key instead of deriving it
    // from that effective path.
    private static let producerBasenames: [String: String] = [
        "source_hashes": "meomeoplayer-source.sha256",
        "artifact_hashes": "meomeoplayer-artifacts.sha256",
        "gfxstream_process_metadata_report_export": expectedReceiptBasename,
    ]

    private static func validateGenericSourceRecordPath(_ path: String) throws {
        guard !path.isEmpty,
              !path.contains("\0"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) else {
            throw ValidationError.unavailable("The guest source inventory contains an unsafe producer path.")
        }
    }

    private static func requireRecordedPath(_ value: Any?, basename: String, label: String) throws -> String {
        guard let value = value as? String,
              !value.isEmpty,
              value.hasPrefix("/"),
              !value.contains("\0"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }),
              !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }),
              URL(fileURLWithPath: value).lastPathComponent == basename else {
            throw ValidationError.unavailable("The \(label) path is not a safe absolute producer path.")
        }
        return value
    }

    private static func validateRelativePackagePath(_ path: String) throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("~"),
              !path.contains("\\"),
              !path.contains("\0"),
              !path.hasSuffix("/"),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw ValidationError.unavailable("The managed package contains an unsafe provenance path.")
        }
    }

    private static func readObject(at url: URL, label: String) throws -> [String: Any] {
        let data = try readData(at: url, label: label)
        do {
            guard let object = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                throw ValidationError.unavailable("The \(label) is not a JSON object.")
            }
            return object
        } catch let error as ValidationError {
            throw error
        } catch {
            throw ValidationError.unavailable("The \(label) is unreadable JSON.")
        }
    }

    private static func readText(at url: URL, label: String) throws -> String {
        let data = try readData(at: url, label: label)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ValidationError.unavailable("The \(label) is not valid UTF-8.")
        }
        return text
    }

    private static func readData(at url: URL, label: String) throws -> Data {
        guard isRegularFile(url), !isSymlink(url) else {
            throw ValidationError.unavailable("The \(label) is missing or is not a regular file.")
        }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= maximumJSONBytes else {
                throw ValidationError.unavailable("The \(label) exceeds the bounded metadata size limit.")
            }
            return try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch let error as ValidationError {
            throw error
        } catch {
            throw ValidationError.unavailable("The \(label) could not be read.")
        }
    }

    private static func sha256(of url: URL, label: String) throws -> String {
        let data = try readData(at: url, label: label)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func jsonEquivalent(_ lhs: Any?, _ rhs: Any) -> Bool {
        guard let lhs,
              JSONSerialization.isValidJSONObject(lhs),
              JSONSerialization.isValidJSONObject(rhs),
              let lhsData = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys]),
              let rhsData = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys]) else {
            return false
        }
        return lhsData == rhsData
    }

    private static func isWithin(_ candidate: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path.hasSuffix("/")
            ? root.standardizedFileURL.path
            : root.standardizedFileURL.path + "/"
        let candidatePath = candidate.standardizedFileURL.path
        return candidatePath == root.standardizedFileURL.path || candidatePath.hasPrefix(rootPath)
    }

    private static func relativePath(_ url: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let value = url.standardizedFileURL.path
        guard value == rootPath || value.hasPrefix(rootPath + "/") else { return "" }
        return String(value.dropFirst(rootPath.count).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    private static func isSymlink(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]) else { return false }
        return values.isSymbolicLink == true
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]) else { return false }
        return values.isRegularFile == true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else { return false }
        return values.isDirectory == true
    }

    private static func validSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70) || ($0.value >= 97 && $0.value <= 102)
        }
    }
}
