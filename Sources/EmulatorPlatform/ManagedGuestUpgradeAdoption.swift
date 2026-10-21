import CryptoKit
import EmulatorCore
import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The report produced by `validate-managed-guest-upgrade-clone.py` is an
/// evidence boundary.  A report is useful to adoption only when it is the
/// passed, content-hashed report for the exact source backup and package
/// paths supplied to the transaction.  This type deliberately exposes the
/// small set of fields the native transaction consumes instead of passing an
/// untyped JSON dictionary into the publisher.
public struct ManagedGuestUpgradeValidationReceipt: Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-clone-validation.v1"

    public let receiptURL: URL
    /// SHA-256 of the exact receipt bytes parsed by this validation gate.
    /// Persisting this digest in the staged descriptor prevents a later
    /// replacement of the JSON file from changing the proof between stage
    /// and commit.
    public let receiptSHA256: String
    public let sourceInstanceURL: URL
    public let sourceTreeDigest: String
    public let sourceTreeContentHashMode: String
    public let currentSystemURL: URL
    public let candidateSystemURL: URL
    public let baseManifestSHA256: String
    public let candidateManifestSHA256: String
    public let candidateVendorSHA256: String
    public let stagedVendorSHA256: String
    public let stagedUserDataSHA256: String
    public let sourceInstanceStopped: Bool
    public let candidateBootPassed: Bool
    public let candidateUserDataWasNotCopied: Bool
    public let compatibility: ManagedGuestUpgradeCompatibilityProof
    public let baselineRuntime: ManagedGuestUpgradeRuntimeBaselineProof
    public let sourceUserData: ManagedGuestUpgradeUserDataProof
    public let sourceBackingChains: ManagedGuestUpgradeBackingProof

    /// Load and validate a report without changing any file.  The parser is
    /// intentionally strict: an older preflight report, a fresh boot report,
    /// or a report with metadata-only state hashes cannot authorize adoption.
    public static func load(from url: URL) throws -> Self {
        let receiptURL = try ManagedGuestUpgradeAdoptionBackend.regularFile(url, field: "validation receipt")
        let attributes = try FileManager.default.attributesOfItem(atPath: receiptURL.path)
        guard let size = attributes[.size] as? NSNumber, size.uint64Value <= 16 * 1024 * 1024 else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("validation receipt exceeds the 16 MiB bound")
        }
        let data: Data
        do {
            data = try Data(contentsOf: receiptURL, options: [.mappedIfSafe])
        } catch {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("cannot read \(receiptURL.path): \(error.localizedDescription)")
        }
        let receiptSHA256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let receiptObject: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("top-level JSON value is not an object")
            }
            receiptObject = value
        } catch let error as ManagedGuestUpgradeAdoptionError {
            throw error
        } catch {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("invalid JSON: \(error.localizedDescription)")
        }

        let schema = try string(receiptObject, key: "schema", path: "schema")
        guard schema == Self.schema else {
            throw ManagedGuestUpgradeAdoptionError.unsupportedSchema(schema)
        }
        guard try string(receiptObject, key: "status", path: "status") == "passed" else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("validation status is not passed")
        }

        let request = try object(receiptObject, key: "request", path: "request")
        let sourcePath = try absolutePath(
            try string(request, key: "instance", path: "request.instance"),
            field: "request.instance"
        )
        let currentPath = try absolutePath(
            try string(request, key: "base_system", path: "request.base_system"),
            field: "request.base_system"
        )
        let candidatePath = try absolutePath(
            try string(request, key: "candidate_system", path: "request.candidate_system"),
            field: "request.candidate_system"
        )
        let baselineEvidencePath = try absolutePath(
            try string(request, key: "baseline_runtime_evidence", path: "request.baseline_runtime_evidence"),
            field: "request.baseline_runtime_evidence"
        )

        let policy = try object(receiptObject, key: "policy", path: "policy")
        try requireBool(policy, key: "installed", equals: false, path: "policy.installed")
        try requireBool(policy, key: "production_cutover", equals: false, path: "policy.production_cutover")
        try requireBool(policy, key: "canonical_mutation_forbidden", equals: true, path: "policy.canonical_mutation_forbidden")
        try requireBool(policy, key: "candidate_userdata_copy_forbidden", equals: true, path: "policy.candidate_userdata_copy_forbidden")
        try requireBool(policy, key: "source_userdata_mutation_forbidden", equals: true, path: "policy.source_userdata_mutation_forbidden")
        try requireBool(policy, key: "userdata_backing_external_ref_forbidden", equals: true, path: "policy.userdata_backing_external_ref_forbidden")
        try requireBool(policy, key: "runtime_baseline_continuity_required", equals: true, path: "policy.runtime_baseline_continuity_required")

        let offlineInstance = try object(receiptObject, key: "offline_instance", path: "offline_instance")
        try requireBool(offlineInstance, key: "checked", equals: true, path: "offline_instance.checked")
        guard let references = offlineInstance["process_references"] as? [Any] else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("offline_instance.process_references must be an array")
        }
        if !references.isEmpty {
            throw ManagedGuestUpgradeAdoptionError.sourceNotStopped
        }

        let sourceReceipts = try object(receiptObject, key: "source_receipts_before", path: "source_receipts_before")
        let instanceReceipt = try object(sourceReceipts, key: "instance", path: "source_receipts_before.instance")
        let tree = try object(instanceReceipt, key: "tree", path: "source_receipts_before.instance.tree")
        let sourceTreeDigest = try sha256(
            string(tree, key: "entries_sha256", path: "source_receipts_before.instance.tree.entries_sha256"),
            field: "source_receipts_before.instance.tree.entries_sha256"
        )
        let contentHashMode = try string(tree, key: "content_hash_mode", path: "source_receipts_before.instance.tree.content_hash_mode")
        guard contentHashMode == "all" else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("the source tree is not content-hashed in full")
        }
        let sourceTreeRoot = try absolutePath(
            try string(tree, key: "root", path: "source_receipts_before.instance.tree.root"),
            field: "source_receipts_before.instance.tree.root"
        )
        guard sourceTreeRoot.standardizedFileURL.path == sourcePath.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("source tree root does not match request.instance")
        }
        try validateFullTreeEntries(tree, path: "source_receipts_before.instance.tree.entries")

        let stagedGuest = try object(receiptObject, key: "staged_guest", path: "staged_guest")
        let baseManifestSHA256 = try sha256(
            string(stagedGuest, key: "base_manifest_sha256", path: "staged_guest.base_manifest_sha256"),
            field: "staged_guest.base_manifest_sha256"
        )
        let candidateManifestSHA256 = try sha256(
            string(stagedGuest, key: "candidate_manifest_sha256", path: "staged_guest.candidate_manifest_sha256"),
            field: "staged_guest.candidate_manifest_sha256"
        )
        try requireBool(stagedGuest, key: "candidate_userdata_copy_forbidden", equals: true, path: "staged_guest.candidate_userdata_copy_forbidden")
        guard let skipped = optionalStringArray(stagedGuest, key: "skipped_candidate_paths"), skipped == ["system-images/android-36/meomeo/arm64-v8a/userdata.img"] else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("candidate userdata was not explicitly skipped")
        }
        let candidateVendorSHA256 = try sha256(
            string(stagedGuest, key: "candidate_vendor_sha256", path: "staged_guest.candidate_vendor_sha256"),
            field: "staged_guest.candidate_vendor_sha256"
        )
        let stagedVendorSHA256 = try sha256(
            string(stagedGuest, key: "staged_vendor_sha256", path: "staged_guest.staged_vendor_sha256"),
            field: "staged_guest.staged_vendor_sha256"
        )
        guard candidateVendorSHA256 == stagedVendorSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("staged vendor inventory does not match the candidate")
        }
        let stagedUserDataSHA256 = try sha256(
            string(stagedGuest, key: "staged_userdata_sha256", path: "staged_guest.staged_userdata_sha256"),
            field: "staged_guest.staged_userdata_sha256"
        )
        guard try string(stagedGuest, key: "staged_userdata_source", path: "staged_guest.staged_userdata_source") == "protected-host-seed-only" else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("staged userdata did not come from the protected host seed")
        }

        let offline = try object(receiptObject, key: "offline", path: "offline")
        let compatibility = try ManagedGuestUpgradeCompatibilityProof.parse(offline: offline, root: receiptObject)
        guard candidateVendorSHA256 == compatibility.vendorCandidateSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("staged vendor digest is not bound to the candidate compatibility proof")
        }
        let runtime = try object(receiptObject, key: "runtime", path: "runtime")
        let verdict = try object(runtime, key: "verdict", path: "runtime.verdict")
        try requireBool(verdict, key: "passed", equals: true, path: "runtime.verdict.passed")
        try requireBool(runtime, key: "source_userdata_not_copied", equals: true, path: "runtime.source_userdata_not_copied")
        let signersExpected = try object(runtime, key: "signer_expected", path: "runtime.signer_expected")
        let signersActual = try object(runtime, key: "signers", path: "runtime.signers")
        try validateSignerContinuity(expected: signersExpected, actual: signersActual)

        let baselineRuntime = try ManagedGuestUpgradeRuntimeBaselineProof.parse(
            root: receiptObject,
            runtime: runtime,
            expectedPath: baselineEvidencePath
        )
        for package in ManagedGuestUpgradeRuntimeBaselineProof.requiredPackages {
            guard let expectedSigner = signersExpected[package] as? String,
                  expectedSigner.caseInsensitiveCompare(baselineRuntime.packages[package]!.baseCertificateSHA256) == .orderedSame else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("runtime signer expectation for \(package) is not bound to the captured baseline")
            }
        }

        let userData = try ManagedGuestUpgradeUserDataProof.parse(root: receiptObject, sourceInstanceURL: sourcePath)
        let backing = try ManagedGuestUpgradeBackingProof.parse(root: receiptObject, sourceInstanceURL: sourcePath)
        try ManagedGuestUpgradeAdoptionBackend.validateExactUserDataFileSet(
            userData: userData,
            backing: backing,
            sourceInstanceURL: sourcePath
        )

        return Self(
            receiptURL: receiptURL,
            receiptSHA256: receiptSHA256,
            sourceInstanceURL: sourcePath,
            sourceTreeDigest: sourceTreeDigest,
            sourceTreeContentHashMode: contentHashMode,
            currentSystemURL: currentPath,
            candidateSystemURL: candidatePath,
            baseManifestSHA256: baseManifestSHA256,
            candidateManifestSHA256: candidateManifestSHA256,
            candidateVendorSHA256: candidateVendorSHA256,
            stagedVendorSHA256: stagedVendorSHA256,
            stagedUserDataSHA256: stagedUserDataSHA256,
            sourceInstanceStopped: true,
            candidateBootPassed: true,
            candidateUserDataWasNotCopied: true,
            compatibility: compatibility,
            baselineRuntime: baselineRuntime,
            sourceUserData: userData,
            sourceBackingChains: backing
        )
    }

    public func validateInputPaths(
        fullBackupURL: URL,
        currentSystemURL: URL,
        candidateSystemURL: URL
    ) throws {
        // The validator receipt records the protected source instance path,
        // while the operator may place its offline APFS backup elsewhere.
        // The backup is therefore bound by the full-tree and userdata hashes
        // in `verifySourceTree`, not by an absolute path copied into the
        // report.
        _ = fullBackupURL
        let expected = [
            ("current system", currentSystemURL, self.currentSystemURL),
            ("candidate system", candidateSystemURL, self.candidateSystemURL)
        ]
        for (label, supplied, recorded) in expected {
            guard supplied.standardizedFileURL.path == recorded.standardizedFileURL.path else {
                throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("\(label) does not match the validation receipt")
            }
        }
    }
}

/// Runtime APK continuity captured from the live source guest before it was
/// stopped and compared byte-for-byte against the disposable clone.  This is
/// deliberately separate from the prebaked GMS bundle digest: package-manager
/// updates in /data are valid state and must survive adoption when the clone
/// proves it reproduced the exact baseline bytes, paths, version and signer.
public struct ManagedGuestUpgradeRuntimeBaselineProof: Equatable, Sendable {
    public static let schema = "meomeoplayer.runtime-app-baseline.v1"
    public static let requiredPackages: Set<String> = [
        "com.android.vending",
        "com.google.android.gms",
        "com.google.android.gsf"
    ]

    public let path: URL
    public let sha256: String
    public let bootID: String
    public let serial: String
    public let packages: [String: ManagedGuestUpgradeRuntimePackageProof]

    fileprivate static func parse(root: [String: Any], runtime: [String: Any], expectedPath: URL) throws -> Self {
        let rawBaseline = try object(root, key: "baseline_runtime_evidence", path: "baseline_runtime_evidence")
        let schema = try string(rawBaseline, key: "schema", path: "baseline_runtime_evidence.schema")
        guard schema == Self.schema else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("baseline runtime evidence has unsupported schema")
        }
        let path = try absolutePath(
            try string(rawBaseline, key: "path", path: "baseline_runtime_evidence.path"),
            field: "baseline_runtime_evidence.path"
        )
        guard path.path == expectedPath.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("baseline runtime evidence path differs between request and report")
        }
        let digest = try ManagedGuestUpgradeValidationReceipt.sha256(
            string(rawBaseline, key: "sha256", path: "baseline_runtime_evidence.sha256"),
            field: "baseline_runtime_evidence.sha256"
        )
        let baselineFile = try ManagedGuestUpgradeAdoptionBackend.regularFile(path, field: "baseline runtime evidence")
        guard try ManagedGuestUpgradeAdoptionBackend.sha256File(baselineFile) == digest else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("baseline runtime evidence bytes changed after validation")
        }
        let bootID = try string(rawBaseline, key: "boot_id", path: "baseline_runtime_evidence.boot_id")
        let serial = try string(rawBaseline, key: "serial", path: "baseline_runtime_evidence.serial")
        let packagesObject = try object(rawBaseline, key: "packages", path: "baseline_runtime_evidence.packages")
        var packages: [String: ManagedGuestUpgradeRuntimePackageProof] = [:]
        for (package, value) in packagesObject {
            guard let record = value as? [String: Any] else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("baseline runtime package \(package) is malformed")
            }
            packages[package] = try ManagedGuestUpgradeRuntimePackageProof.parse(
                record,
                path: "baseline_runtime_evidence.packages.\(package)",
                requireBasePath: true
            )
        }
        guard Self.requiredPackages.isSubset(of: Set(packages.keys)) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("baseline runtime evidence omits a required Google package")
        }

        let continuity = try object(runtime, key: "baseline_runtime_continuity", path: "runtime.baseline_runtime_continuity")
        try requireBool(continuity, key: "passed", equals: true, path: "runtime.baseline_runtime_continuity.passed")
        guard try string(continuity, key: "schema", path: "runtime.baseline_runtime_continuity.schema") == schema,
              try string(continuity, key: "path", path: "runtime.baseline_runtime_continuity.path") == path.path,
              try ManagedGuestUpgradeValidationReceipt.sha256(string(continuity, key: "sha256", path: "runtime.baseline_runtime_continuity.sha256"), field: "runtime.baseline_runtime_continuity.sha256") == digest,
              try string(continuity, key: "baseline_boot_id", path: "runtime.baseline_runtime_continuity.baseline_boot_id") == bootID,
              try string(continuity, key: "baseline_serial", path: "runtime.baseline_runtime_continuity.baseline_serial") == serial else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("runtime baseline continuity is not bound to the captured baseline")
        }
        let continuityPackages = try object(continuity, key: "packages", path: "runtime.baseline_runtime_continuity.packages")
        for package in Self.requiredPackages {
            guard let value = continuityPackages[package] as? [String: Any] else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("runtime baseline continuity omits \(package)")
            }
            try requireBool(value, key: "passed", equals: true, path: "runtime.baseline_runtime_continuity.packages.\(package).passed")
            let observed = try ManagedGuestUpgradeRuntimePackageProof.parse(
                value,
                path: "runtime.baseline_runtime_continuity.packages.\(package)",
                expectedBasePath: packages[package]?.basePath
            )
            guard observed == packages[package] else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("clone runtime \(package) does not equal the captured baseline")
            }
        }

        return Self(path: path, sha256: digest, bootID: bootID, serial: serial, packages: packages)
    }
}

public struct ManagedGuestUpgradeRuntimePackageProof: Equatable, Sendable {
    public let versionCode: String
    public let paths: [String]
    public let apkSHA256: [String: String]
    public let basePath: String
    public let baseCertificateSHA256: String
    public let baseV3Verified: Bool

    fileprivate static func parse(
        _ value: [String: Any],
        path: String,
        requireBasePath: Bool = false,
        expectedBasePath: String? = nil
    ) throws -> Self {
        let versionCode: String
        if let number = value["version_code"] as? NSNumber, !(value["version_code"] is Bool) {
            versionCode = number.stringValue
        } else if let stringValue = value["version_code"] as? String, stringValue.allSatisfy(\.isNumber), !stringValue.isEmpty {
            versionCode = stringValue
        } else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).version_code is invalid")
        }
        guard let rawPaths = value["paths"] as? [String], !rawPaths.isEmpty,
              rawPaths.allSatisfy({
                  $0.hasPrefix("/") &&
                  !$0.contains("\0") &&
                  !$0.contains("\n") &&
                  !$0.contains("\r") &&
                  !$0.split(separator: "/").contains("..")
              }),
              Set(rawPaths).count == rawPaths.count else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).paths is invalid")
        }
        let hashesObject = try object(value, key: "apk_sha256", path: "\(path).apk_sha256")
        var hashes: [String: String] = [:]
        for (apkPath, digestValue) in hashesObject {
            guard rawPaths.contains(apkPath), let digestValue = digestValue as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).apk_sha256 has an unexpected path")
            }
            hashes[apkPath] = try sha256(digestValue, field: "\(path).apk_sha256.\(apkPath)")
        }
        guard Set(hashes.keys) == Set(rawPaths) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).apk_sha256 does not cover every APK path")
        }
        let certificate = try sha256(
            string(value, key: "base_certificate_sha256", path: "\(path).base_certificate_sha256"),
            field: "\(path).base_certificate_sha256"
        )
        try requireBool(value, key: "base_v3_verified", equals: true, path: "\(path).base_v3_verified")
        let basePath: String
        if let recordedBasePath = value["base_path"] as? String {
            guard rawPaths.contains(recordedBasePath) else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).base_path is invalid")
            }
            basePath = recordedBasePath
        } else if let expectedBasePath, rawPaths.contains(expectedBasePath) {
            // The audit's runtime continuity result is intentionally a
            // comparison record and omits base_path; bind it to the
            // already validated baseline package record instead of
            // inventing a path from an untrusted runtime result.
            basePath = expectedBasePath
        } else if !requireBasePath, rawPaths.count == 1, let onlyPath = rawPaths.first {
            basePath = onlyPath
        } else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).base_path is invalid or omitted")
        }
        if let expectedBasePath, basePath != expectedBasePath {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(path).base_path does not match the captured baseline")
        }
        return Self(
            versionCode: versionCode,
            paths: rawPaths.sorted(),
            apkSHA256: hashes,
            basePath: basePath,
            baseCertificateSHA256: certificate,
            baseV3Verified: true
        )
    }
}

public struct ManagedGuestUpgradeCompatibilityProof: Equatable, Sendable {
    public let family: [String: String]
    public let sourceIdentity: [String: String]
    public let kernelSHA256: String
    public let ramdiskSHA256: String
    public let gmsSHA256: String
    public let vendorBaseSHA256: String
    public let vendorCandidateSHA256: String
    public let rootProtocol: [String: String]
    public let platformSignerContinuity: Bool

    fileprivate static func parse(offline: [String: Any], root: [String: Any]) throws -> Self {
        let familyObject = try object(offline, key: "family", path: "offline.family")
        let family = try familyObject.reduce(into: [String: String]()) { result, pair in
            let normalized: String?
            if let value = pair.value as? String {
                normalized = value
            } else if let number = pair.value as? NSNumber {
                normalized = number.stringValue
            } else {
                normalized = nil
            }
            guard let value = normalized, !value.isEmpty else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("offline.family.\(pair.key) is not a non-empty string")
            }
            result[pair.key] = value
        }
        guard !family.isEmpty else { throw ManagedGuestUpgradeAdoptionError.invalidReceipt("offline.family is empty") }
        let requiredFamilyFields: Set<String> = ["product", "product_id", "variant", "abi", "api_level"]
        guard requiredFamilyFields.isSubset(of: Set(family.keys)) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("offline.family does not bind the complete guest identity")
        }
        let sourceObject = try object(offline, key: "source", path: "offline.source")
        let sourceIdentity = try ["source_tag", "manifest_commit", "goldfish_commit"].reduce(into: [String: String]()) { result, key in
            result[key] = try string(sourceObject, key: key, path: "offline.source.\(key)")
        }
        let kernel = try sha256(string(offline, key: "kernel_sha256", path: "offline.kernel_sha256"), field: "offline.kernel_sha256")
        let ramdisk = try sha256(string(offline, key: "ramdisk_sha256", path: "offline.ramdisk_sha256"), field: "offline.ramdisk_sha256")
        let gms = try object(offline, key: "gms", path: "offline.gms")
        let bundle = try sha256(string(gms, key: "bundle_source_sha256", path: "offline.gms.bundle_source_sha256"), field: "offline.gms.bundle_source_sha256")
        let baseGuest = try sha256(string(gms, key: "base_guest_sha256", path: "offline.gms.base_guest_sha256"), field: "offline.gms.base_guest_sha256")
        let candidateGuest = try sha256(string(gms, key: "candidate_guest_sha256", path: "offline.gms.candidate_guest_sha256"), field: "offline.gms.candidate_guest_sha256")
        guard bundle == baseGuest, baseGuest == candidateGuest else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("GMS digest continuity is not proven")
        }
        guard let roles = gms["roles"] as? [String: Any],
              Set(roles.keys) == Set(["play_store", "gms_core", "gsf"]) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("GMS package inventory is missing")
        }
        let expectedRolePackages = [
            "play_store": "com.android.vending",
            "gms_core": "com.google.android.gms",
            "gsf": "com.google.android.gsf"
        ]
        for (role, expectedPackage) in expectedRolePackages {
            guard let record = roles[role] as? [String: Any],
                  let package = record["package"] as? String,
                  package == expectedPackage,
                  let apk = record["apk"] as? String, !apk.isEmpty,
                  let apkDigest = record["sha256"] as? String,
                  try ManagedGuestUpgradeValidationReceipt.sha256(apkDigest, field: "offline.gms.roles.\(role).sha256") == apkDigest.lowercased(),
                  let signer = record["signer_cert_sha256"] as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("GMS package inventory role \(role) is malformed")
            }
            _ = try ManagedGuestUpgradeValidationReceipt.sha256(signer, field: "offline.gms.roles.\(role).signer_cert_sha256")
        }
        let vendor = try object(offline, key: "vendor", path: "offline.vendor")
        let vendorBase = try sha256(string(vendor, key: "base_sha256", path: "offline.vendor.base_sha256"), field: "offline.vendor.base_sha256")
        let vendorCandidate = try sha256(string(vendor, key: "candidate_sha256", path: "offline.vendor.candidate_sha256"), field: "offline.vendor.candidate_sha256")
        guard let vendorSame = vendor["same"] as? Bool,
              vendorSame == (vendorBase == vendorCandidate) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("vendor continuity proof is inconsistent")
        }
        try requireBool(offline, key: "protected_host_guest_match", equals: true, path: "offline.protected_host_guest_match")
        let userdata = try object(offline, key: "userdata", path: "offline.userdata")
        try requireBool(userdata, key: "candidate_copy_forbidden", equals: true, path: "offline.userdata.candidate_copy_forbidden")
        _ = try sha256(string(userdata, key: "base_sha256", path: "offline.userdata.base_sha256"), field: "offline.userdata.base_sha256")
        _ = try sha256(string(userdata, key: "candidate_sha256", path: "offline.userdata.candidate_sha256"), field: "offline.userdata.candidate_sha256")
        guard let userdataPolicy = userdata["policy"] as? String,
              userdataPolicy == "unchanged" || userdataPolicy == "candidate-present-but-never-copied" else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("offline userdata policy is not copy-forbidden")
        }
        let protocolObject = try object(offline, key: "root_protocol", path: "offline.root_protocol")
        let protocolProof = protocolObject.reduce(into: [String: String]()) { result, pair in
            if let value = pair.value as? String { result[pair.key] = value }
            else if let number = pair.value as? NSNumber { result[pair.key] = number.stringValue }
        }
        guard !protocolProof.isEmpty else { throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("root protocol continuity proof is empty") }
        guard protocolProof["version"] == "1",
              protocolProof["source_only"] == "1" || protocolProof["source_only"]?.lowercased() == "true",
              let protocolFiles = protocolObject["files_sha256"] as? [String: Any],
              Set(protocolFiles.keys) == Set([
                  "protocol/meomeo_root_protocol.h",
                  "rootd/meomeorootd.cpp",
                  "su/meomeo-su.cpp",
                  "root-shell/meomeo-root-shell.cpp"
              ]) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("root protocol continuity proof is incomplete")
        }
        for (path, digest) in protocolFiles {
            guard path.hasPrefix("protocol/") || path.hasPrefix("rootd/") || path.hasPrefix("su/") || path.hasPrefix("root-shell/"),
                  let digest = digest as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("root protocol source inventory is malformed")
            }
            _ = try ManagedGuestUpgradeValidationReceipt.sha256(digest, field: "offline.root_protocol.files_sha256.\(path)")
        }

        // The signer maps are part of the same report as the runtime verdict.
        // Keep the check here as a typed fact so a caller cannot accidentally
        // omit signer continuity while reusing the model.
        let runtime = try object(root, key: "runtime", path: "runtime")
        let expected = try object(runtime, key: "signer_expected", path: "runtime.signer_expected")
        let actual = try object(runtime, key: "signers", path: "runtime.signers")
        try validateSignerContinuity(expected: expected, actual: actual)

        return Self(
            family: family,
            sourceIdentity: sourceIdentity,
            kernelSHA256: kernel,
            ramdiskSHA256: ramdisk,
            gmsSHA256: bundle,
            vendorBaseSHA256: vendorBase,
            vendorCandidateSHA256: vendorCandidate,
            rootProtocol: protocolProof,
            platformSignerContinuity: true
        )
    }
}

public struct ManagedGuestUpgradeUserDataProof: Equatable, Sendable {
    public let avdRelativePath: String
    public let contentHashMode: String
    public let files: [ManagedGuestUpgradeUserDataFile]

    fileprivate static func parse(root: [String: Any], sourceInstanceURL: URL) throws -> Self {
        let value = try object(root, key: "source_userdata_receipt_before", path: "source_userdata_receipt_before")
        let avd = try absolutePath(
            try string(value, key: "avd", path: "source_userdata_receipt_before.avd"),
            field: "source_userdata_receipt_before.avd"
        )
        let sourcePrefix = sourceInstanceURL.standardizedFileURL.path + "/"
        guard avd.path.hasPrefix(sourcePrefix) else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("userdata proof AVD is outside the source instance")
        }
        let avdRelativePath = String(avd.path.dropFirst(sourcePrefix.count))
        guard !avdRelativePath.isEmpty,
              !avdRelativePath.split(separator: "/").contains(where: { $0 == ".." }) else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata AVD path is unsafe")
        }
        let mode = try string(value, key: "content_hash_mode", path: "source_userdata_receipt_before.content_hash_mode")
        guard mode == "all" else { throw ManagedGuestUpgradeAdoptionError.invalidReceipt("userdata proof is not content-hashed in full") }
        guard let rawFiles = value["files"] as? [[String: Any]], !rawFiles.isEmpty else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata proof has no files")
        }
        let files = try rawFiles.map { row -> ManagedGuestUpgradeUserDataFile in
            let path = try string(row, key: "relative_path", path: "source_userdata_receipt_before.files.relative_path")
            guard !path.isEmpty, !path.split(separator: "/").contains(where: { $0 == ".." }) else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata path is unsafe: \(path)")
            }
            let digest = try sha256(string(row, key: "sha256", path: "source_userdata_receipt_before.files.sha256"), field: "source_userdata_receipt_before.files.sha256")
            return ManagedGuestUpgradeUserDataFile(relativePath: path, sha256: digest)
        }
        guard Set(files.map(\.relativePath)).count == files.count else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata proof contains duplicate file paths")
        }
        return Self(avdRelativePath: avdRelativePath, contentHashMode: mode, files: files)
    }
}

public struct ManagedGuestUpgradeUserDataFile: Equatable, Sendable {
    public let relativePath: String
    public let sha256: String
}

public struct ManagedGuestUpgradeBackingProof: Equatable, Sendable {
    public let sourceAVDURL: URL
    public let chains: [ManagedGuestUpgradeBackingChain]
    public let hasAbsoluteInTreeReferences: Bool

    fileprivate static func parse(root: [String: Any], sourceInstanceURL: URL) throws -> Self {
        let primary = try object(root, key: "source_backing_chain_before", path: "source_backing_chain_before")
        let avd = try absolutePath(try string(primary, key: "avd", path: "source_backing_chain_before.avd"), field: "source_backing_chain_before.avd")
        let expectedAVDPrefix = sourceInstanceURL.standardizedFileURL.path + "/"
        guard avd.path.hasPrefix(expectedAVDPrefix) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("backing proof AVD is outside the source instance")
        }
        // The validator emits a second receipt for cache/encryption qcow2
        // files.  Adoption consumes it too, so a clean userdata chain cannot
        // hide an external or staging reference in another AVD disk.
        let auxiliary = try object(root, key: "source_auxiliary_backing_chain_before", path: "source_auxiliary_backing_chain_before")
        let auxiliaryAVD = try absolutePath(
            try string(auxiliary, key: "avd", path: "source_auxiliary_backing_chain_before.avd"),
            field: "source_auxiliary_backing_chain_before.avd"
        )
        guard auxiliaryAVD.standardizedFileURL.path == avd.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("auxiliary backing proof names a different AVD")
        }

        var absoluteInTree = false
        func parseGroup(_ value: [String: Any], path: String, requireImages: Bool) throws -> [ManagedGuestUpgradeBackingChain] {
            guard let rawImages = value["images"] as? [[String: Any]] else {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid(path + " has no qcow2 images")
            }
            if requireImages && rawImages.isEmpty {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid(path + " has no qcow2 images")
            }
            return try rawImages.map { image -> ManagedGuestUpgradeBackingChain in
                let imagePath = try absolutePath(try string(image, key: "image", path: path + ".images.image"), field: path + ".images.image")
                guard imagePath.path.hasPrefix(avd.path + "/") else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow image is outside the source AVD")
                }
                guard let rawChain = image["chain"] as? [[String: Any]], !rawChain.isEmpty else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow image has no chain entries")
                }
                let entries = try rawChain.map { entry -> ManagedGuestUpgradeBackingReference in
                    let entryPath = try absolutePath(try string(entry, key: "path", path: path + ".images.chain.path"), field: path + ".images.chain.path")
                    guard entryPath.path.hasPrefix(avd.path + "/") else {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow chain image escapes the source AVD")
                    }
                    if let external = entry["backing_external"] as? Bool, external {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow chain contains an external backing file")
                    }
                    let backingPath: String?
                    if let backing = entry["backing_relative_path"] as? String {
                        guard !backing.isEmpty, !backing.hasPrefix("/"),
                              !backing.split(separator: "/").contains(where: { $0 == ".." }) else {
                            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow backing relative path is unsafe")
                        }
                        let expectedBacking = avd.appendingPathComponent(backing).standardizedFileURL
                        if let recordedBacking = entry["backing_path"] as? String {
                            let recordedBackingURL = try absolutePath(
                                recordedBacking,
                                field: path + ".images.chain.backing_path"
                            )
                            guard recordedBackingURL.path == expectedBacking.path else {
                                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow backing path disagrees with its relative path")
                            }
                        } else {
                            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow backing image has no resolved backing path")
                        }
                        backingPath = backing
                    } else if entry["backing_path"] is NSNull || entry["backing_path"] == nil {
                        backingPath = nil
                    } else {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow backing path is not normalized")
                    }
                    let absolute = (entry["backing_filename_is_absolute"] as? Bool) == true
                    guard let imageFormat = entry["format"] as? String,
                          imageFormat == "qcow2" || imageFormat == "raw" else {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("unsupported qcow image format")
                    }
                    let backingFormat = entry["backing_format"] as? String
                    if let backingFormat, backingFormat != "qcow2", backingFormat != "raw" {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("unsupported qcow backing format")
                    }
                    if backingPath == nil && (absolute || backingFormat != nil) {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("terminal qcow image has a backing header")
                    }
                    if backingPath != nil && backingFormat == nil {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow backing image has no format")
                    }
                    absoluteInTree = absoluteInTree || absolute
                    return ManagedGuestUpgradeBackingReference(
                        relativePath: entryPath.path.replacingOccurrences(of: avd.path + "/", with: "", options: .anchored),
                        imageFormat: imageFormat,
                        backingRelativePath: backingPath,
                        backingFilenameWasAbsolute: absolute,
                        backingFormat: backingFormat
                    )
                }
                guard entries.first?.relativePath == imagePath.path.replacingOccurrences(
                    of: avd.path + "/",
                    with: "",
                    options: .anchored
                ) else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid(
                        "qcow chain does not start at its declared image"
                    )
                }
                return ManagedGuestUpgradeBackingChain(
                    relativeImagePath: imagePath.path.replacingOccurrences(of: avd.path + "/", with: "", options: .anchored),
                    entries: entries
                )
            }
        }
        let chains = try parseGroup(primary, path: "source_backing_chain_before", requireImages: true)
            + parseGroup(auxiliary, path: "source_auxiliary_backing_chain_before", requireImages: false)
        guard Set(chains.map(\.relativeImagePath)).count == chains.count else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("source backing proof contains duplicate qcow images")
        }
        let entryPaths = chains.flatMap { $0.entries.map(\.relativePath) }
        guard Set(entryPaths).count == entryPaths.count else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("source backing proof contains duplicate chain files")
        }
        return Self(sourceAVDURL: avd, chains: chains, hasAbsoluteInTreeReferences: absoluteInTree)
    }
}

public struct ManagedGuestUpgradeBackingChain: Equatable, Sendable {
    public let relativeImagePath: String
    public let entries: [ManagedGuestUpgradeBackingReference]
}

public struct ManagedGuestUpgradeBackingReference: Equatable, Sendable {
    public let relativePath: String
    public let imageFormat: String
    public let backingRelativePath: String?
    public let backingFilenameWasAbsolute: Bool
    public let backingFormat: String?
}

public struct ManagedGuestUpgradeStagedTransaction: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-transaction.v1"

    public let transactionID: UUID
    public let instanceID: UUID
    public let receiptURL: URL
    public let receiptSHA256: String
    public let sourceBackupURL: URL
    public let canonicalInstanceURL: URL
    /// The managed-system package that was verified as the base before the
    /// external system installer ran.  The installer moves this package to a
    /// generated `MeoMeoAndroid.previous-*.meomeosystem` sibling before it
    /// publishes the candidate at `installedCandidateSystemURL`.
    public let preinstallBaseSystemURL: URL
    /// The transfer package that was verified while staging.  It is retained
    /// as provenance in the descriptor; commit does not trust this path as
    /// proof that the canonical destination was installed.
    public let candidateSourceSystemURL: URL
    /// The exact managed-system destination that the external installer must
    /// publish.  This is captured from the verified pre-install base path;
    /// it is not reconstructed from a caller-supplied identity string.
    public let installedCandidateSystemURL: URL
    public let stagedInstanceURL: URL
    public let rollbackInstanceURL: URL
    public let journalURL: URL
    public let sourceTreeDigest: String
    public let baseManifestSHA256: String
    public let candidateManifestSHA256: String

    public init(
        transactionID: UUID,
        instanceID: UUID,
        receiptURL: URL,
        receiptSHA256: String,
        sourceBackupURL: URL,
        canonicalInstanceURL: URL,
        preinstallBaseSystemURL: URL,
        candidateSourceSystemURL: URL,
        installedCandidateSystemURL: URL,
        stagedInstanceURL: URL,
        rollbackInstanceURL: URL,
        journalURL: URL,
        sourceTreeDigest: String,
        baseManifestSHA256: String,
        candidateManifestSHA256: String
    ) {
        self.transactionID = transactionID
        self.instanceID = instanceID
        self.receiptURL = receiptURL
        self.receiptSHA256 = receiptSHA256
        self.sourceBackupURL = sourceBackupURL
        self.canonicalInstanceURL = canonicalInstanceURL
        self.preinstallBaseSystemURL = preinstallBaseSystemURL
        self.candidateSourceSystemURL = candidateSourceSystemURL
        self.installedCandidateSystemURL = installedCandidateSystemURL
        self.stagedInstanceURL = stagedInstanceURL
        self.rollbackInstanceURL = rollbackInstanceURL
        self.journalURL = journalURL
        self.sourceTreeDigest = sourceTreeDigest
        self.baseManifestSHA256 = baseManifestSHA256
        self.candidateManifestSHA256 = candidateManifestSHA256
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case transactionID = "transaction_id"
        case instanceID = "instance_id"
        case receiptURL = "receipt_url"
        case receiptSHA256 = "receipt_sha256"
        case sourceBackupURL = "source_backup_url"
        case canonicalInstanceURL = "canonical_instance_url"
        case preinstallBaseSystemURL = "preinstall_base_system_url"
        case candidateSourceSystemURL = "candidate_source_system_url"
        case installedCandidateSystemURL = "installed_candidate_system_url"
        case stagedInstanceURL = "staged_instance_url"
        case rollbackInstanceURL = "rollback_instance_url"
        case journalURL = "journal_url"
        case sourceTreeDigest = "source_tree_digest"
        case baseManifestSHA256 = "base_manifest_sha256"
        case candidateManifestSHA256 = "candidate_manifest_sha256"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schema, forKey: .schema)
        try container.encode(transactionID, forKey: .transactionID)
        try container.encode(instanceID, forKey: .instanceID)
        try container.encode(receiptURL, forKey: .receiptURL)
        try container.encode(receiptSHA256, forKey: .receiptSHA256)
        try container.encode(sourceBackupURL, forKey: .sourceBackupURL)
        try container.encode(canonicalInstanceURL, forKey: .canonicalInstanceURL)
        try container.encode(preinstallBaseSystemURL, forKey: .preinstallBaseSystemURL)
        try container.encode(candidateSourceSystemURL, forKey: .candidateSourceSystemURL)
        try container.encode(installedCandidateSystemURL, forKey: .installedCandidateSystemURL)
        try container.encode(stagedInstanceURL, forKey: .stagedInstanceURL)
        try container.encode(rollbackInstanceURL, forKey: .rollbackInstanceURL)
        try container.encode(journalURL, forKey: .journalURL)
        try container.encode(sourceTreeDigest, forKey: .sourceTreeDigest)
        try container.encode(baseManifestSHA256, forKey: .baseManifestSHA256)
        try container.encode(candidateManifestSHA256, forKey: .candidateManifestSHA256)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema,
                in: container,
                debugDescription: "unsupported managed guest upgrade transaction schema \(schema)"
            )
        }
        transactionID = try container.decode(UUID.self, forKey: .transactionID)
        instanceID = try container.decode(UUID.self, forKey: .instanceID)
        receiptURL = try container.decode(URL.self, forKey: .receiptURL)
        receiptSHA256 = try container.decode(String.self, forKey: .receiptSHA256)
        sourceBackupURL = try container.decode(URL.self, forKey: .sourceBackupURL)
        canonicalInstanceURL = try container.decode(URL.self, forKey: .canonicalInstanceURL)
        preinstallBaseSystemURL = try container.decode(URL.self, forKey: .preinstallBaseSystemURL)
        candidateSourceSystemURL = try container.decode(URL.self, forKey: .candidateSourceSystemURL)
        installedCandidateSystemURL = try container.decode(URL.self, forKey: .installedCandidateSystemURL)
        stagedInstanceURL = try container.decode(URL.self, forKey: .stagedInstanceURL)
        rollbackInstanceURL = try container.decode(URL.self, forKey: .rollbackInstanceURL)
        journalURL = try container.decode(URL.self, forKey: .journalURL)
        sourceTreeDigest = try container.decode(String.self, forKey: .sourceTreeDigest)
        baseManifestSHA256 = try container.decode(String.self, forKey: .baseManifestSHA256)
        candidateManifestSHA256 = try container.decode(String.self, forKey: .candidateManifestSHA256)
    }
}

public struct ManagedGuestUpgradeCommitResult: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-commit.v1"

    public let transactionID: UUID
    public let canonicalInstanceURL: URL
    public let retainedRollbackInstanceURL: URL
    public let journalURL: URL
    public let candidateManifestSHA256: String
    public let status: String
    public init(
        transactionID: UUID,
        canonicalInstanceURL: URL,
        retainedRollbackInstanceURL: URL,
        journalURL: URL,
        candidateManifestSHA256: String,
        status: String = "committed"
    ) {
        self.transactionID = transactionID
        self.canonicalInstanceURL = canonicalInstanceURL
        self.retainedRollbackInstanceURL = retainedRollbackInstanceURL
        self.journalURL = journalURL
        self.candidateManifestSHA256 = candidateManifestSHA256
        self.status = status
    }
}

public struct ManagedGuestUpgradeRecoveryResult: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-recovery.v1"

    public let transactionID: UUID
    public let status: String
    public let canonicalInstanceURL: URL
    public let journalURL: URL

    public init(transactionID: UUID, status: String, canonicalInstanceURL: URL, journalURL: URL) {
        self.transactionID = transactionID
        self.status = status
        self.canonicalInstanceURL = canonicalInstanceURL
        self.journalURL = journalURL
    }
}

public struct ManagedGuestUpgradePackageRollbackJournal: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-package-rollback.v1"

    public let schema: String
    public let transactionID: UUID
    public var state: String
    public let candidateSystemURL: URL
    public let preservedBaseSystemURL: URL
    public let failedCandidateSystemURL: URL
    public let candidateManifestSHA256: String
    public let baseManifestSHA256: String

    public init(
        transactionID: UUID,
        state: String,
        candidateSystemURL: URL,
        preservedBaseSystemURL: URL,
        failedCandidateSystemURL: URL,
        candidateManifestSHA256: String,
        baseManifestSHA256: String
    ) {
        self.schema = Self.schema
        self.transactionID = transactionID
        self.state = state
        self.candidateSystemURL = candidateSystemURL
        self.preservedBaseSystemURL = preservedBaseSystemURL
        self.failedCandidateSystemURL = failedCandidateSystemURL
        self.candidateManifestSHA256 = candidateManifestSHA256
        self.baseManifestSHA256 = baseManifestSHA256
    }
}

public struct ManagedGuestUpgradePackageRollbackResult: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-package-rollback-result.v1"

    public let transactionID: UUID
    public let status: String
    public let restoredBaseSystemURL: URL
    public let failedCandidateSystemURL: URL
    public let journalURL: URL

    public init(
        transactionID: UUID,
        status: String,
        restoredBaseSystemURL: URL,
        failedCandidateSystemURL: URL,
        journalURL: URL
    ) {
        self.transactionID = transactionID
        self.status = status
        self.restoredBaseSystemURL = restoredBaseSystemURL
        self.failedCandidateSystemURL = failedCandidateSystemURL
        self.journalURL = journalURL
    }
}

public struct ManagedGuestUpgradeRollbackJournal: Codable, Equatable, Sendable {
    public static let schema = "meomeoplayer.managed-guest-upgrade-rollback.v1"

    public let schema: String
    public let transactionID: UUID
    public let instanceID: UUID
    public var state: String
    public let sourceBackupURL: URL
    public let canonicalInstanceURL: URL
    public let preinstallBaseSystemURL: URL
    public let candidateSourceSystemURL: URL
    public let installedCandidateSystemURL: URL
    public let stagedInstanceURL: URL
    public let rollbackInstanceURL: URL
    public let receiptURL: URL
    public let receiptSHA256: String
    public let sourceTreeDigest: String
    public let candidateManifestSHA256: String
    public var qcowHeaderRepairs: [ManagedGuestUpgradeQCOWHeaderRepair]

    public init(
        transactionID: UUID,
        instanceID: UUID,
        state: String,
        sourceBackupURL: URL,
        canonicalInstanceURL: URL,
        preinstallBaseSystemURL: URL,
        candidateSourceSystemURL: URL,
        installedCandidateSystemURL: URL,
        stagedInstanceURL: URL,
        rollbackInstanceURL: URL,
        receiptURL: URL,
        receiptSHA256: String,
        sourceTreeDigest: String,
        candidateManifestSHA256: String,
        qcowHeaderRepairs: [ManagedGuestUpgradeQCOWHeaderRepair] = []
    ) {
        self.schema = Self.schema
        self.transactionID = transactionID
        self.instanceID = instanceID
        self.state = state
        self.sourceBackupURL = sourceBackupURL
        self.canonicalInstanceURL = canonicalInstanceURL
        self.preinstallBaseSystemURL = preinstallBaseSystemURL
        self.candidateSourceSystemURL = candidateSourceSystemURL
        self.installedCandidateSystemURL = installedCandidateSystemURL
        self.stagedInstanceURL = stagedInstanceURL
        self.rollbackInstanceURL = rollbackInstanceURL
        self.receiptURL = receiptURL
        self.receiptSHA256 = receiptSHA256
        self.sourceTreeDigest = sourceTreeDigest
        self.candidateManifestSHA256 = candidateManifestSHA256
        self.qcowHeaderRepairs = qcowHeaderRepairs
    }
}

public struct ManagedGuestUpgradeQCOWHeaderRepair: Codable, Equatable, Sendable {
    public let overlayURL: URL
    public let oldBacking: URL?
    public let newBacking: URL
    public let format: String

    public init(overlayURL: URL, oldBacking: URL?, newBacking: URL, format: String) {
        self.overlayURL = overlayURL
        self.oldBacking = oldBacking
        self.newBacking = newBacking
        self.format = format
    }
}

public enum ManagedGuestUpgradeAdoptionError: LocalizedError, Equatable, Sendable {
    case invalidReceipt(String)
    case unsupportedSchema(String)
    case pathBindingMismatch(String)
    case sourceNotStopped
    case sourceChanged(expected: String, actual: String)
    case packageMismatch(String)
    case compatibilityProofFailed(String)
    case qcowChainInvalid(String)
    case candidateInstallationMismatch(String)
    case stageAlreadyExists(URL)
    case invalidTransaction(String)
    case stageFailed(String)
    case publishFailed(String)
    case rollbackFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidReceipt(let message): return "Guest upgrade validation receipt is invalid: \(message)."
        case .unsupportedSchema(let schema): return "Unsupported guest upgrade validation receipt schema: \(schema)."
        case .pathBindingMismatch(let message): return "Guest upgrade receipt path binding failed: \(message)."
        case .sourceNotStopped: return "The validated source instance was not proven stopped."
        case .sourceChanged(let expected, let actual): return "The protected source instance changed (expected \(expected), got \(actual))."
        case .packageMismatch(let message): return "Guest upgrade package binding failed: \(message)."
        case .compatibilityProofFailed(let message): return "Guest upgrade compatibility proof failed: \(message)."
        case .qcowChainInvalid(let message): return "Guest userdata qcow2 chain is invalid: \(message)."
        case .candidateInstallationMismatch(let message): return "Installed candidate does not match the validated target: \(message)."
        case .stageAlreadyExists(let url): return "Guest upgrade stage already exists: \(url.path)."
        case .invalidTransaction(let message): return "Guest upgrade transaction is invalid: \(message)."
        case .stageFailed(let message): return "Guest upgrade staging failed: \(message)."
        case .publishFailed(let message): return "Guest upgrade publication failed: \(message)."
        case .rollbackFailed(let message): return "Guest upgrade rollback failed: \(message)."
        }
    }
}

/// Shared, side-effect-bounded helpers for the runtime transaction.  The
/// helpers are internal so UI and ordinary `prepare` cannot accidentally use
/// the adoption path.  Public models above are the only adoption contract.
enum ManagedGuestUpgradeAdoptionBackend {
    static let maxTreeEntries = 200_000

    static func regularFile(_ url: URL, field: String) throws -> URL {
        let candidate = url.standardizedFileURL
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(field) is missing or is a directory: \(candidate.path)")
        }
        guard !isSymlink(candidate) else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(field) must not be a symlink: \(candidate.path)")
        }
        return candidate
    }

    static func realDirectory(_ url: URL, field: String) throws -> URL {
        let candidate = url.standardizedFileURL
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("\(field) is missing or is not a directory: \(candidate.path)")
        }
        guard !isSymlink(candidate) else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("\(field) must not be a symlink: \(candidate.path)")
        }
        return candidate
    }

    static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// Resolve the only path where a failed candidate may be retained while
    /// an outer managed-system package rollback is in progress.  This value is
    /// persisted in the package rollback journal, so it must be revalidated
    /// before every recovery attempt rather than trusted merely because the
    /// journal decoded successfully.
    static func validatePrivatePackageRollbackPath(
        _ persistedURL: URL,
        transactionRoot: URL,
        transactionID: UUID
    ) throws -> URL {
        let root = transactionRoot.standardizedFileURL
        let expected = root.appendingPathComponent(
            "failed-candidate-\(transactionID.uuidString).meomeosystem",
            isDirectory: true
        ).standardizedFileURL
        let candidate = persistedURL.standardizedFileURL
        guard candidate.path == expected.path,
              candidate.lastPathComponent == expected.lastPathComponent,
              candidate.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame,
              candidate.path == root.appendingPathComponent(candidate.lastPathComponent, isDirectory: true).standardizedFileURL.path,
              !isSymlink(root),
              !isSymlink(candidate),
              !isSymlink(expected) else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "persisted failed candidate path is outside the private transaction rollback location"
            )
        }
        return expected
    }

    /// Resolve the one journal location owned by a guest-upgrade transaction.
    /// The persisted URL is accepted only when it is the exact regular file
    /// below the exact transaction directory; lexical containment alone would
    /// allow aliases or a symlink to redirect journal reads and writes.
    static func validatePrivateTransactionJournalPath(
        _ persistedURL: URL,
        transactionRoot: URL,
        filename: String = "rollback-journal.json"
    ) throws -> URL {
        let root = transactionRoot.standardizedFileURL
        let expected = root.appendingPathComponent(filename, isDirectory: false).standardizedFileURL
        let journal = persistedURL.standardizedFileURL
        var rootIsDirectory = ObjCBool(false)
        var journalIsDirectory = ObjCBool(false)
        let journalIsRegular: Bool
        if let attributes = try? FileManager.default.attributesOfItem(atPath: journal.path),
           let type = attributes[.type] as? FileAttributeType {
            journalIsRegular = type == .typeRegular
        } else {
            journalIsRegular = false
        }
        guard journal.path == expected.path,
              !isSymlink(root),
              !isSymlink(journal),
              FileManager.default.fileExists(atPath: root.path, isDirectory: &rootIsDirectory),
              rootIsDirectory.boolValue,
              FileManager.default.fileExists(atPath: journal.path, isDirectory: &journalIsDirectory),
              !journalIsDirectory.boolValue,
              journalIsRegular else {
            throw ManagedGuestUpgradeAdoptionError.invalidTransaction(
                "transaction journal must be the regular \(filename) below its transaction directory"
            )
        }
        return journal
    }

    static func fullTreeDigest(of root: URL) throws -> String {
        let root = try realDirectory(root, field: "tree root")
        var entries: [TreeEntry] = []
        try walk(root: root, relative: "", entries: &entries)
        guard entries.count <= maxTreeEntries else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("source tree contains too many entries")
        }
        entries.sort { $0.path < $1.path }
        let encoder = JSONEncoder()
        // Keep this byte representation compatible with the Python validation
        // helper, whose canonical JSON does not escape `/` in relative paths.
        // Without this option the two implementations enumerate the same
        // files but produce different source-tree digests.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(entries)
        return digest(data)
    }

    static func treeEntries(of root: URL) throws -> [TreeEntry] {
        let root = try realDirectory(root, field: "tree root")
        var entries: [TreeEntry] = []
        try walk(root: root, relative: "", entries: &entries)
        entries.sort { $0.path < $1.path }
        return entries
    }

    private static func walk(root: URL, relative: String, entries: inout [TreeEntry]) throws {
        let directory = relative.isEmpty ? root : root.appendingPathComponent(relative, isDirectory: true)
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("cannot enumerate \(directory.path): \(error.localizedDescription)")
        }
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let childRelative = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
            if isSymlink(child) {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: child.path)
                let resolved = child.deletingLastPathComponent()
                    .appendingPathComponent(target)
                    .standardizedFileURL
                let rootPrefix = root.standardizedFileURL.path.hasSuffix("/")
                    ? root.standardizedFileURL.path
                    : root.standardizedFileURL.path + "/"
                guard !target.hasPrefix("/"),
                      resolved.path.hasPrefix(rootPrefix),
                      FileManager.default.fileExists(atPath: resolved.path) else {
                    throw ManagedGuestUpgradeAdoptionError.stageFailed("tree contains an escaping symlink: \(childRelative)")
                }
                entries.append(TreeEntry(path: childRelative, kind: "symlink", target: target))
                continue
            }
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory) else {
                throw ManagedGuestUpgradeAdoptionError.stageFailed("tree entry disappeared: \(child.path)")
            }
            if isDirectory.boolValue {
                try walk(root: root, relative: childRelative, entries: &entries)
            } else {
                let attributes = try FileManager.default.attributesOfItem(atPath: child.path)
                guard let size = (attributes[.size] as? NSNumber)?.uint64Value else {
                    throw ManagedGuestUpgradeAdoptionError.stageFailed("cannot read file size: \(child.path)")
                }
                let blocks = allocatedBlocks(at: child)
                entries.append(TreeEntry(path: childRelative, kind: "regular", size: size, blocks: blocks, sha256: try fileDigest(child)))
            }
            guard entries.count <= maxTreeEntries else {
                throw ManagedGuestUpgradeAdoptionError.stageFailed("source tree contains too many entries")
            }
        }
    }

    private static func fileDigest(_ url: URL) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("cannot open \(url.path): \(error.localizedDescription)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256File(_ url: URL) throws -> String {
        try fileDigest(url)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func allocatedBlocks(at url: URL) -> Int64? {
#if canImport(Darwin)
        var info = stat()
        let result = url.path.withCString { stat($0, &info) }
        guard result == 0 else { return nil }
        return Int64(info.st_blocks)
#else
        return nil
#endif
    }

    static func verifySourceTree(_ receipt: ManagedGuestUpgradeValidationReceipt, at backup: URL) throws {
        let actual = try fullTreeDigest(of: backup)
        guard actual == receipt.sourceTreeDigest else {
            throw ManagedGuestUpgradeAdoptionError.sourceChanged(expected: receipt.sourceTreeDigest, actual: actual)
        }
        // The receipt's sourceInstanceURL is the canonical instance binding,
        // while `backup` is the separately supplied offline copy.  The full
        // tree digest above and the complete relative userdata file hashes
        // below bind that copy; requiring its absolute path to equal the
        // canonical URL would reject every valid offline backup.
        try verifyUserData(receipt.sourceUserData, below: backup)
    }

    /// The userdata receipt and the qemu-img proof must describe the same
    /// complete set of AVD image files.  A partial userdata receipt could
    /// otherwise hash only the terminal image while an unbound cache,
    /// encryption, or overlay file changed underneath the transaction.
    static func validateExactUserDataFileSet(
        userData: ManagedGuestUpgradeUserDataProof,
        backing: ManagedGuestUpgradeBackingProof,
        sourceInstanceURL: URL
    ) throws {
        let expectedAVD = sourceInstanceURL
            .appendingPathComponent(userData.avdRelativePath, isDirectory: true)
            .standardizedFileURL
        guard expectedAVD.path == backing.sourceAVDURL.standardizedFileURL.path else {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch(
                "userdata and backing proofs name different AVD directories"
            )
        }
        let userdataPaths = userData.files.map(\.relativePath)
        let backingPaths = backing.chains.flatMap { $0.entries.map(\.relativePath) }
        guard Set(userdataPaths).count == userdataPaths.count else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata proof contains duplicate file paths")
        }
        guard Set(backingPaths).count == backingPaths.count else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("source backing proof contains duplicate chain files")
        }
        guard Set(userdataPaths) == Set(backingPaths) else {
            let missing = Set(backingPaths).subtracting(userdataPaths).sorted().joined(separator: ", ")
            let extra = Set(userdataPaths).subtracting(backingPaths).sorted().joined(separator: ", ")
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid(
                "userdata proof does not exactly cover backing files (missing: \(missing); extra: \(extra))"
            )
        }
    }

    /// Bind the compatibility receipt back to the bytes and provenance that
    /// the managed-system loader actually verified.  The validator receipt is
    /// an independent gate, but adoption also checks these package identities
    /// at the handoff so a replaced package cannot satisfy a stale report.
    static func verifyGuestImageContinuity(
        _ receipt: ManagedGuestUpgradeValidationReceipt,
        current: VerifiedManagedAndroidSystem,
        candidate: VerifiedManagedAndroidSystem
    ) throws {
        func inventoryDigest(_ system: VerifiedManagedAndroidSystem, filename: String) throws -> String {
            let root = system.root.standardizedFileURL
            let image = system.image.directory.standardizedFileURL
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard image.path.hasPrefix(prefix) else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("managed image directory escapes its package root")
            }
            let relative = String(image.path.dropFirst(prefix.count)) + "/" + filename
            guard let entry = system.manifest.files.first(where: { $0.path == relative && $0.kind == .regular }) else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("managed package inventory is missing \(relative)")
            }
            return entry.sha256.lowercased()
        }

        for (filename, expected) in [
            ("kernel-ranchu", receipt.compatibility.kernelSHA256),
            ("ramdisk.img", receipt.compatibility.ramdiskSHA256),
            ("vendor.img", receipt.compatibility.vendorBaseSHA256)
        ] {
            let currentDigest = try inventoryDigest(current, filename: filename)
            let candidateDigest = try inventoryDigest(candidate, filename: filename)
            let candidateExpected = filename == "vendor.img"
                ? receipt.compatibility.vendorCandidateSHA256
                : expected
            guard currentDigest == expected, candidateDigest == candidateExpected else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("\(filename) does not match the validated image proof")
            }
        }

        func guestProvenance(_ system: VerifiedManagedAndroidSystem) throws -> [String: Any] {
            let path = system.root.appendingPathComponent(system.manifest.guestSourceProvenance.path)
            let data = try Data(contentsOf: path, options: [.mappedIfSafe])
            guard let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
                throw ManagedGuestUpgradeAdoptionError.packageMismatch("guest provenance is not a JSON object")
            }
            return object
        }
        let currentProvenance = try guestProvenance(current)
        let candidateProvenance = try guestProvenance(candidate)
        for (key, expected) in receipt.compatibility.sourceIdentity {
            guard currentProvenance[key] as? String == expected,
                  candidateProvenance[key] as? String == expected else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("guest provenance \(key) does not match the validated source identity")
            }
        }
        guard currentProvenance["root_service"] as? String == "meomeorootd",
              currentProvenance["root_client"] as? String == "su",
              candidateProvenance["root_service"] as? String == "meomeorootd",
              candidateProvenance["root_client"] as? String == "su" else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("managed root protocol route changed")
        }
        guard let currentGMSValue = currentProvenance["google_bundle_sha256"] as? String,
              let candidateGMSValue = candidateProvenance["google_bundle_sha256"] as? String else {
            throw ManagedGuestUpgradeAdoptionError.packageMismatch("guest provenance has no Google bundle digest")
        }
        let currentGMS = try sha256(currentGMSValue, field: "guest_source_provenance.google_bundle_sha256")
        let candidateGMS = try sha256(candidateGMSValue, field: "guest_source_provenance.google_bundle_sha256")
        guard currentGMS == receipt.compatibility.gmsSHA256,
              candidateGMS == receipt.compatibility.gmsSHA256 else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("managed package GMS provenance does not match the validated input bundle")
        }
    }

    static func verifyUserData(
        _ proof: ManagedGuestUpgradeUserDataProof,
        below root: URL,
        expectedSource: URL? = nil
    ) throws {
        let root = try realDirectory(root, field: "userdata tree root")
        if let expectedSource, expectedSource.standardizedFileURL.path != root.standardizedFileURL.path {
            throw ManagedGuestUpgradeAdoptionError.pathBindingMismatch("userdata proof root does not match the supplied source")
        }
        let avd = try realDirectory(
            root.appendingPathComponent(proof.avdRelativePath, isDirectory: true),
            field: "userdata proof AVD"
        )
        for item in proof.files {
            guard !item.relativePath.hasPrefix("/"),
                  !item.relativePath.split(separator: "/").contains(where: { $0 == ".." }) else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("source userdata path is unsafe: \(item.relativePath)")
            }
            let file = avd.appendingPathComponent(item.relativePath)
            guard FileManager.default.fileExists(atPath: file.path), !isSymlink(file) else {
                throw ManagedGuestUpgradeAdoptionError.sourceChanged(expected: item.sha256, actual: "missing userdata \(item.relativePath)")
            }
            let actualHash = try fileDigest(file)
            guard actualHash == item.sha256 else {
                throw ManagedGuestUpgradeAdoptionError.sourceChanged(expected: item.sha256, actual: actualHash)
            }
        }
    }

    static func avdDirectory(in instance: URL, preferredName: String? = nil) throws -> URL {
        let avdHome = try realDirectory(instance.appendingPathComponent("avd-home", isDirectory: true), field: "instance avd-home")
        let directories = try FileManager.default.contentsOfDirectory(at: avdHome, includingPropertiesForKeys: nil, options: [])
            .filter { !isSymlink($0) && (($0.pathExtension == "avd") || preferredName == $0.lastPathComponent) }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if let preferredName, let preferred = directories.first(where: { $0.lastPathComponent == preferredName }) {
            return preferred.standardizedFileURL
        }
        guard directories.count == 1, let only = directories.first else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("instance must contain exactly one AVD directory")
        }
        return only.standardizedFileURL
    }

    /// Return the candidate package's own qemu-img after rechecking the
    /// manifest inventory and bytes.  Adoption must not fall back to PATH or
    /// a host Homebrew installation for qcow inspection or repair.
    static func validatedQEMUImageURL(for candidate: VerifiedManagedAndroidSystem) throws -> URL {
        let root = candidate.root.standardizedFileURL
        let expectedEngine = root.appendingPathComponent("emulator/emulator", isDirectory: false).standardizedFileURL
        guard !isSymlink(root), candidate.sdk.emulator.standardizedFileURL.path == expectedEngine.path else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("candidate emulator path is not bound to its package root")
        }
        let qemu = root.appendingPathComponent("emulator/qemu-img", isDirectory: false).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard qemu.path.hasPrefix(prefix), !isSymlink(qemu), FileManager.default.isExecutableFile(atPath: qemu.path) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("candidate package qemu-img is missing or not executable")
        }
        guard let inventoryEntry = candidate.manifest.files.first(where: {
            $0.path == "emulator/qemu-img" && $0.kind == .regular
        }) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("candidate package inventory does not bind emulator/qemu-img")
        }
        let actual: String
        do {
            actual = try sha256File(qemu)
        } catch {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("candidate package qemu-img cannot be hashed: \(error.localizedDescription)")
        }
        guard actual.caseInsensitiveCompare(inventoryEntry.sha256) == .orderedSame else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("candidate package qemu-img hash does not match its verified inventory")
        }
        return qemu
    }

    /// Validate every qcow2 chain at its final production path.  Relative
    /// backing names naturally survive the atomic folder move; an absolute
    /// in-tree name is repaired on the staged copy after publication.  Any
    /// external, missing, cyclic, or stage/backup path is rejected.
    static func repairPublishedAbsoluteBackings(
        instance: URL,
        proof: ManagedGuestUpgradeBackingProof,
        qemu: URL
    ) async throws -> [ManagedGuestUpgradeQCOWHeaderRepair] {
        guard proof.hasAbsoluteInTreeReferences else { return [] }
        let avd = try avdDirectory(in: instance)
        guard !isSymlink(qemu), FileManager.default.isExecutableFile(atPath: qemu.path) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("validated candidate qemu-img is unavailable for qcow2 header repair")
        }
        var repairs: [ManagedGuestUpgradeQCOWHeaderRepair] = []
        for chain in proof.chains {
            for entry in chain.entries where entry.backingFilenameWasAbsolute {
                guard let backingRelativePath = entry.backingRelativePath,
                      let backingFormat = entry.backingFormat else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("absolute qcow2 backing has no in-tree target or format")
                }
                let overlay = avd.appendingPathComponent(entry.relativePath)
                let newBacking = avd.appendingPathComponent(backingRelativePath)
                guard FileManager.default.fileExists(atPath: overlay.path),
                      FileManager.default.fileExists(atPath: newBacking.path),
                      !isSymlink(overlay), !isSymlink(newBacking) else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow2 header repair target is missing")
                }
                let oldBacking = try await currentBackingPath(
                    qemu: qemu,
                    image: overlay,
                    relativeTo: overlay.deletingLastPathComponent()
                )
                guard oldBacking.path != newBacking.standardizedFileURL.path else { continue }
                let result: ProcessResult
                do {
                    result = try await ProcessRunner.run(
                        executable: qemu,
                        arguments: ["rebase", "-u", "-b", newBacking.path, "-F", backingFormat, overlay.path],
                        timeout: 60
                    )
                } catch {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img rebase failed: \(error.localizedDescription)")
                }
                guard result.succeeded else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img rebase failed for \(overlay.path): \(result.text)")
                }
                repairs.append(ManagedGuestUpgradeQCOWHeaderRepair(
                    overlayURL: overlay,
                    oldBacking: oldBacking,
                    newBacking: newBacking,
                    format: backingFormat
                ))
            }
        }
        return repairs
    }

    private static func currentBackingPath(
        qemu: URL,
        image: URL,
        relativeTo base: URL
    ) async throws -> URL {
        let result = try await ProcessRunner.run(
            executable: qemu,
            arguments: ["info", "--output=json", image.path],
            timeout: 60
        )
        guard result.succeeded else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img info failed for \(image.path)")
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.stdout, options: [.fragmentsAllowed]) as? [String: Any],
              let raw = (object["backing-filename"] as? String) ?? (object["full-backing-filename"] as? String) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("absolute qcow2 backing header is unreadable")
        }
        return URL(fileURLWithPath: raw, relativeTo: base).standardizedFileURL
    }

    static func validatePublishedBackingChains(
        instance: URL,
        proof: ManagedGuestUpgradeBackingProof,
        qemu: URL
    ) async throws {
        let avd = try avdDirectory(in: instance)
        guard !isSymlink(qemu), FileManager.default.isExecutableFile(atPath: qemu.path) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("validated candidate qemu-img is unavailable for final backing-chain validation")
        }
        let expectedImages = Set(proof.chains.map(\.relativeImagePath))
        let actualImages = Set(try FileManager.default.contentsOfDirectory(at: avd, includingPropertiesForKeys: nil, options: [])
            .filter { $0.pathExtension == "qcow2" && !isSymlink($0) && FileManager.default.fileExists(atPath: $0.path) }
            .map { $0.lastPathComponent })
        guard actualImages == expectedImages else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published qcow2 inventory differs from the validated source")
        }
        for chain in proof.chains {
            let image = avd.appendingPathComponent(chain.relativeImagePath)
            guard FileManager.default.fileExists(atPath: image.path), !isSymlink(image) else {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published userdata image is missing: \(chain.relativeImagePath)")
            }
            let result: ProcessResult
            do {
                result = try await ProcessRunner.run(
                    executable: qemu,
                    arguments: ["info", "--backing-chain", "--output=json", image.path],
                    timeout: 60
                )
            } catch {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img info failed: \(error.localizedDescription)")
            }
            guard result.succeeded else {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img info failed for \(image.path): \(result.text)")
            }
            let object: Any
            do { object = try JSONSerialization.jsonObject(with: result.stdout, options: [.fragmentsAllowed]) }
            catch { throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qemu-img returned invalid JSON for \(image.path)") }
            guard let entries = object as? [[String: Any]], entries.count == chain.entries.count else {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain depth changed for \(chain.relativeImagePath)")
            }
            let expectedCurrent = image.standardizedFileURL
            var current = expectedCurrent
            var seen: Set<String> = []
            for (index, entry) in entries.enumerated() {
                guard let filename = entry["filename"] as? String else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain entry has no filename")
                }
                let actualPath = URL(fileURLWithPath: filename, relativeTo: image.deletingLastPathComponent()).standardizedFileURL
                guard actualPath.path == current.path, !seen.contains(actualPath.path) else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain is discontinuous or cyclic")
                }
                seen.insert(actualPath.path)
                guard actualPath.path.hasPrefix(avd.path + "/"), !isSymlink(actualPath),
                      FileManager.default.fileExists(atPath: actualPath.path) else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain escapes the final AVD")
                }
                guard let expectedEntry = chain.entries[safe: index],
                      expectedEntry.relativePath == actualPath.path.replacingOccurrences(of: avd.path + "/", with: "", options: .anchored)
                else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain image does not match the validation receipt")
                }
                guard let actualFormat = entry["format"] as? String,
                      actualFormat == expectedEntry.imageFormat else {
                    throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain image format changed")
                }
                let backingRaw = (entry["backing-filename"] as? String) ?? (entry["full-backing-filename"] as? String)
                if let backingRaw {
                    let backing = URL(fileURLWithPath: backingRaw, relativeTo: actualPath.deletingLastPathComponent()).standardizedFileURL
                    guard backing.path.hasPrefix(avd.path + "/"), !isSymlink(backing),
                          FileManager.default.fileExists(atPath: backing.path),
                          let expectedBacking = expectedEntry.backingRelativePath,
                          expectedBacking == backing.path.replacingOccurrences(of: avd.path + "/", with: "", options: .anchored),
                          let actualBackingFormat = entry["backing-filename-format"] as? String,
                          actualBackingFormat == expectedEntry.backingFormat
                    else {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published backing reference is external or points at a staging/backup path")
                    }
                    current = backing
                } else {
                    guard index == entries.count - 1, expectedEntry.backingRelativePath == nil else {
                        throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published chain terminated unexpectedly")
                    }
                }
            }
        }
    }

    static func validatePublishedUserData(
        instance: URL,
        proof: ManagedGuestUpgradeUserDataProof,
        allowedHeaderRepairs: [ManagedGuestUpgradeQCOWHeaderRepair]
    ) throws {
        let avd = try avdDirectory(in: instance)
        let allowed = Set(allowedHeaderRepairs.map { repair in
            repair.overlayURL.standardizedFileURL.path.replacingOccurrences(
                of: avd.path + "/",
                with: "",
                options: .anchored
            )
        })
        let expectedFiles = Set(proof.files.map(\.relativePath))
        guard allowed.isSubset(of: expectedFiles) else {
            throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("qcow header repair list contains an unproven image")
        }
        for file in proof.files {
            let path = avd.appendingPathComponent(file.relativePath)
            guard FileManager.default.fileExists(atPath: path.path), !isSymlink(path) else {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("published userdata file is missing: \(file.relativePath)")
            }
            let actual = try fileDigest(path)
            if actual != file.sha256 && !allowed.contains(file.relativePath) {
                throw ManagedGuestUpgradeAdoptionError.qcowChainInvalid("unapproved userdata image bytes changed: \(file.relativePath)")
            }
        }
    }

    /// Validate the path-bearing portion of the copied QEMU hardware
    /// configuration after the instance has reached its final canonical
    /// location. The staged clone may retain the source's absolute paths;
    /// those are accepted only when they already resolve to the final AVD and
    /// the installed candidate package. No blind rewrite is performed.
    static func validatePublishedHardwareConfiguration(
        instance: URL,
        candidate: VerifiedManagedAndroidSystem
    ) throws {
        let avd = try avdDirectory(in: instance)
        let hardwareURL = avd.appendingPathComponent("hardware-qemu.ini")
        let hardware = try regularFile(hardwareURL, field: "published hardware-qemu.ini")
        let contents: String
        do {
            contents = try String(contentsOf: hardware, encoding: .utf8)
        } catch {
            throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch(
                "published hardware-qemu.ini is unreadable: \(error.localizedDescription)"
            )
        }
        var values: [String: String] = [:]
        for line in contents.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let separator = text.firstIndex(of: "=") else { continue }
            let key = text[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text[text.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            values[key] = value
        }

        let expected: [String: (URL, Bool)] = [
            "disk.dataPartition.path": (avd.appendingPathComponent("userdata-qemu.img"), false),
            "disk.cachePartition.path": (avd.appendingPathComponent("cache.img"), false),
            "disk.encryptionKeyPartition.path": (avd.appendingPathComponent("encryptionkey.img"), false),
            "android.sdk.root": (candidate.sdk.root, true),
            "android.avd.home": (avd.deletingLastPathComponent(), true),
            "kernel.path": (candidate.image.directory.appendingPathComponent("kernel-ranchu"), false),
            "disk.ramdisk.path": (candidate.image.directory.appendingPathComponent("ramdisk.img"), false),
            "disk.systemPartition.initPath": (candidate.image.directory.appendingPathComponent("system.img"), false),
            "disk.vendorPartition.initPath": (candidate.image.directory.appendingPathComponent("vendor.img"), false)
        ]
        for (key, (expectedURL, directory)) in expected {
            guard let recorded = values[key], !recorded.isEmpty else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch(
                    "published hardware-qemu.ini is missing \(key)"
                )
            }
            let actualURL = URL(fileURLWithPath: recorded).standardizedFileURL
            guard actualURL.path == expectedURL.standardizedFileURL.path else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch(
                    "published hardware-qemu.ini \(key) points at \(actualURL.path), expected \(expectedURL.path)"
                )
            }
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: actualURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue == directory,
                  !isSymlink(actualURL) else {
                throw ManagedGuestUpgradeAdoptionError.candidateInstallationMismatch(
                    "published hardware-qemu.ini \(key) resolves to a missing or redirected path"
                )
            }
        }
    }

    static func cloneAPFS(source: URL, destination: URL) throws {
        _ = try realDirectory(source, field: "APFS clone source")
        let destination = destination.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) && !isSymlink(destination) else {
            throw ManagedGuestUpgradeAdoptionError.stageAlreadyExists(destination)
        }
#if os(macOS)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let result = try runSync(executable: URL(fileURLWithPath: "/bin/cp"), arguments: ["-cR", source.path, staging.path], timeout: 120)
        guard result.status == 0 else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("cp -cR failed: \(result.output)")
        }
        let cloned = staging.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        guard FileManager.default.fileExists(atPath: cloned.path), !isSymlink(cloned) else {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("APFS clone did not produce a complete directory")
        }
        try FileManager.default.moveItem(at: cloned, to: destination)
#else
        throw ManagedGuestUpgradeAdoptionError.stageFailed("guest upgrade adoption requires macOS/APFS; refusing a non-APFS copy")
#endif
    }

    static func runSync(executable: URL, arguments: [String], timeout: TimeInterval) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch {
            throw ManagedGuestUpgradeAdoptionError.stageFailed("cannot run \(executable.path): \(error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            throw ManagedGuestUpgradeAdoptionError.stageFailed("\(executable.lastPathComponent) timed out")
        }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, String(output.prefix(32_768)))
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(value)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: [.atomic])
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary, backupItemName: nil, options: .usingNewMetadataOnly)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    struct TreeEntry: Encodable {
        let path: String
        let kind: String
        let size: UInt64?
        let blocks: Int64?
        let sha256: String?
        let target: String?
        init(path: String, kind: String, size: UInt64? = nil, blocks: Int64? = nil, sha256: String? = nil, target: String? = nil) {
            self.path = path; self.kind = kind; self.size = size; self.blocks = blocks; self.sha256 = sha256; self.target = target
        }
        enum CodingKeys: String, CodingKey { case path, kind, size, blocks, sha256, target }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(path, forKey: .path); try c.encode(kind, forKey: .kind)
            try c.encodeIfPresent(size, forKey: .size); try c.encodeIfPresent(blocks, forKey: .blocks)
            try c.encodeIfPresent(sha256, forKey: .sha256); try c.encodeIfPresent(target, forKey: .target)
        }
    }
}

fileprivate extension ManagedGuestUpgradeValidationReceipt {
    static func object(_ parent: [String: Any], key: String, path: String) throws -> [String: Any] {
        guard let value = parent[key] as? [String: Any] else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(path) is missing or not an object")
        }
        return value
    }

    static func string(_ parent: [String: Any], key: String, path: String) throws -> String {
        guard let value = parent[key] as? String, !value.isEmpty else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(path) is missing or empty")
        }
        return value
    }

    static func optionalStringArray(_ parent: [String: Any], key: String) -> [String]? {
        parent[key] as? [String]
    }

    static func requireBool(_ parent: [String: Any], key: String, equals expected: Bool, path: String) throws {
        guard let value = parent[key] as? Bool, value == expected else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(path) must be \(expected)")
        }
    }

    static func absolutePath(_ value: String, field: String) throws -> URL {
        let url = URL(fileURLWithPath: value).standardizedFileURL
        guard value.hasPrefix("/"), url.pathComponents.allSatisfy({ $0 != ".." }) else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(field) must be an absolute safe path")
        }
        return url
    }

    static func sha256(_ value: String, field: String) throws -> String {
        let normalized = value.lowercased()
        guard normalized.count == 64, normalized.allSatisfy({ $0.isHexDigit }) else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(field) is not a SHA-256 digest")
        }
        return normalized
    }

    static func validateFullTreeEntries(_ tree: [String: Any], path: String) throws {
        guard let entries = tree["entries"] as? [[String: Any]], !entries.isEmpty else {
            throw ManagedGuestUpgradeAdoptionError.invalidReceipt("\(path) is missing or empty")
        }
        for entry in entries {
            let relative = try string(entry, key: "path", path: "\(path).path")
            guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains(where: { $0 == ".." }) else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("tree entry escapes its root: \(relative)")
            }
            let kind = try string(entry, key: "kind", path: "\(path).kind")
            if kind == "regular" {
                _ = try sha256(string(entry, key: "sha256", path: "\(path).sha256"), field: "\(path).sha256")
            } else if kind == "symlink" {
                _ = try string(entry, key: "target", path: "\(path).target")
            } else {
                throw ManagedGuestUpgradeAdoptionError.invalidReceipt("unsupported tree entry kind: \(kind)")
            }
        }
    }

    static func validateSignerContinuity(expected: [String: Any], actual: [String: Any]) throws {
        let requiredPackages: Set<String> = [
            "dev.meomeoplayer.home",
            "dev.meomeoplayer.root",
            "com.android.vending",
            "com.google.android.gms",
            "com.google.android.gsf"
        ]
        guard requiredPackages.isSubset(of: Set(expected.keys)) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed(
                "platform signer proof omits Home, Root, or a required Google package"
            )
        }
        guard requiredPackages.isSubset(of: Set(actual.keys)) else {
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed(
                "runtime signer proof omits Home, Root, or a required Google package"
            )
        }
        for (package, expectedValue) in expected {
            guard let expectedDigest = expectedValue as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("platform signer digest is malformed for \(package)")
            }
            let normalizedExpected = try sha256(expectedDigest, field: "runtime.signer_expected.\(package)")
            guard let actualValue = actual[package] as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("runtime signer proof omits \(package)")
            }
            let normalizedActual = try sha256(actualValue, field: "runtime.signers.\(package)")
            guard normalizedActual.caseInsensitiveCompare(normalizedExpected) == .orderedSame else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("platform signer mismatch for \(package)")
            }
        }
        for package in requiredPackages where !expected.keys.contains(package) {
            // The subset guard above makes this unreachable; keeping the
            // branch explicit prevents a future change from weakening the
            // required signer set silently.
            throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("platform signer proof omits \(package)")
        }
        for package in actual.keys where expected[package] == nil {
            guard let actualDigest = actual[package] as? String else {
                throw ManagedGuestUpgradeAdoptionError.compatibilityProofFailed("runtime signer digest is malformed for \(package)")
            }
            _ = try sha256(actualDigest, field: "runtime.signers.\(package)")
        }
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

fileprivate func object(_ parent: [String: Any], key: String, path: String) throws -> [String: Any] {
    try ManagedGuestUpgradeValidationReceipt.object(parent, key: key, path: path)
}

fileprivate func string(_ parent: [String: Any], key: String, path: String) throws -> String {
    try ManagedGuestUpgradeValidationReceipt.string(parent, key: key, path: path)
}

fileprivate func sha256(_ value: String, field: String) throws -> String {
    try ManagedGuestUpgradeValidationReceipt.sha256(value, field: field)
}

fileprivate func absolutePath(_ value: String, field: String) throws -> URL {
    try ManagedGuestUpgradeValidationReceipt.absolutePath(value, field: field)
}

fileprivate func requireBool(_ parent: [String: Any], key: String, equals expected: Bool, path: String) throws {
    try ManagedGuestUpgradeValidationReceipt.requireBool(parent, key: key, equals: expected, path: path)
}

fileprivate func validateSignerContinuity(expected: [String: Any], actual: [String: Any]) throws {
    try ManagedGuestUpgradeValidationReceipt.validateSignerContinuity(expected: expected, actual: actual)
}
