import Foundation
import AppKit
import EmulatorNative
import EmulatorPlatform
import EmulatorCore
import Darwin
import CryptoKit

private struct RuntimeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The `system-install` command is deliberately the only CLI operation with
/// an alternate data root.  Keeping this parser next to the command makes it
/// impossible for a process environment variable or another command to
/// silently redirect the canonical store.
struct SystemInstallArguments: Equatable, Sendable {
    let packagePath: String
    let promotionReceiptPath: String?
    let inputTopologyReceiptPath: String?
    let dataDirectoryPath: String?
}

/// Developer bring-up CLI. Artifact checks do not attach to running VMs;
/// selftests create only their own disposable bare-metal guest.
@main
struct MeoMeoRuntimeCLI {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count >= 2, ["verify", "smoke", "disk-smoke", "android-verify", "android-cleanup", "system-verify", "system-install", "current-host-promotion-review", "gpu0042-host-promotion-review", "gpu0043-host-promotion-review", "guest-upgrade-adopt", "surface-snapshot"].contains(args[0]) else {
                throw RuntimeFailure(message: "Usage: MeoMeoRuntime verify MANIFEST | smoke MANIFEST REPORT | disk-smoke MANIFEST REPORT | android-verify RECEIPT ACCEPTANCE | android-cleanup SMOKE_REPORT | system-verify SYSTEM_PACKAGE | system-install SYSTEM_PACKAGE [--promotion-receipt RECEIPT] [--input-topology-receipt RECEIPT] [--data-directory ABSOLUTE_DIRECTORY] | current-host-promotion-review CANDIDATE_SYSTEM RUNTIME_PROOF OUTPUT_RECEIPT | gpu0042-host-promotion-review CANDIDATE_SYSTEM RUNTIME_PROOF OUTPUT_RECEIPT | gpu0043-host-promotion-review CANDIDATE_SYSTEM RUNTIME_PROOF OUTPUT_RECEIPT | surface-snapshot SERVICE PID NEW_ABSOLUTE_PNG | guest-upgrade-adopt stage RECEIPT FULL_BACKUP CURRENT_SYSTEM CANDIDATE_SYSTEM INSTANCE_UUID TRANSACTION_JSON | guest-upgrade-adopt commit TRANSACTION_JSON PRESERVED_BASE_SYSTEM INSTANCE_UUID | guest-upgrade-adopt recover TRANSACTION_JSON INSTANCE_UUID | guest-upgrade-adopt rollback-package TRANSACTION_JSON PRESERVED_BASE_SYSTEM INSTANCE_UUID")
            }
            if args[0] == "surface-snapshot" {
                guard args.count == 4 else {
                    throw RuntimeFailure(message: "surface-snapshot requires an exact IOSurface service name, expected engine PID, and a new absolute PNG path")
                }
                let serviceName = args[1]
                guard !serviceName.isEmpty,
                      !serviceName.utf8.contains(0),
                      serviceName.utf8.count < 128 else {
                    throw RuntimeFailure(message: "surface-snapshot service name is empty, contains NUL, or exceeds the native transport limit")
                }
                guard let expectedServerPID = Int32(args[2]), expectedServerPID > 0 else {
                    throw RuntimeFailure(message: "surface-snapshot PID must be a positive 32-bit process ID")
                }
                guard args[3].hasPrefix("/"),
                      URL(fileURLWithPath: args[3]).pathExtension.lowercased() == "png" else {
                    throw RuntimeFailure(message: "surface-snapshot output must be a new absolute path ending in .png")
                }
                let result = try IOSurfaceSnapshot.capture(
                    serviceName: serviceName,
                    expectedServerPID: expectedServerPID,
                    outputURL: URL(fileURLWithPath: args[3]),
                    timeoutMilliseconds: 1_000
                )
                try emit([
                    "schema": "meomeoplayer.iosurface-snapshot.v1",
                    "status": "captured",
                    "service": result.serviceName,
                    "expected_server_pid": result.expectedServerPID,
                    "server_pid_fence": result.expectedServerPID,
                    "engine_pid": result.expectedServerPID,
                    "output": result.outputURL.path,
                    "width": result.width,
                    "height": result.height,
                    "bytes_per_row": result.bytesPerRow,
                    "pixel_format": String(format: "0x%08x", result.pixelFormat),
                    "sequence": result.sequence,
                    "generation": result.generation,
                    "rgba_bytes": result.rgbaBytes,
                    "png_bytes": result.pngBytes,
                    "capture_count": 1,
                    "transport": "separate authenticated IOSurfaceDisplayTransport lease",
                    "production_render_loop_changed": false
                ])
                return
            }
            if args[0] == "guest-upgrade-adopt" {
                guard args.count >= 3 else {
                    throw RuntimeFailure(message: "guest-upgrade-adopt requires an explicit stage or commit mode; it never performs both phases in one call")
                }
                switch args[1] {
                case "stage":
                    guard args.count == 8 else {
                        throw RuntimeFailure(message: "guest-upgrade-adopt stage requires receipt, full backup, current system, candidate system, instance UUID and transaction JSON path")
                    }
                    try await stageGuestUpgrade(
                        receipt: args[2],
                        fullBackup: args[3],
                        currentSystem: args[4],
                        candidateSystem: args[5],
                        instanceID: args[6],
                        transactionOutput: args[7]
                    )
                case "commit":
                    guard args.count == 5 else {
                        throw RuntimeFailure(message: "guest-upgrade-adopt commit requires transaction JSON path, installer-preserved base system and instance UUID")
                    }
                    try await commitGuestUpgrade(
                        transactionInput: args[2],
                        preservedBaseSystem: args[3],
                        instanceID: args[4]
                    )
                case "recover":
                    guard args.count == 4 else {
                        throw RuntimeFailure(message: "guest-upgrade-adopt recover requires transaction JSON path and instance UUID")
                    }
                    try await recoverGuestUpgrade(
                        transactionInput: args[2],
                        instanceID: args[3]
                    )
                case "rollback-package":
                    guard args.count == 5 else {
                        throw RuntimeFailure(message: "guest-upgrade-adopt rollback-package requires transaction JSON path, installer-preserved base system and instance UUID")
                    }
                    try await rollbackGuestUpgradePackage(
                        transactionInput: args[2],
                        preservedBaseSystem: args[3],
                        instanceID: args[4]
                    )
                default:
                    throw RuntimeFailure(message: "guest-upgrade-adopt mode must be stage, commit, recover, or rollback-package; package installation runs between stage and commit")
                }
                return
            }
            if args[0] == "system-install" {
                let installArguments = try parseSystemInstallArguments(Array(args.dropFirst()))
                try await installSystemPackage(
                    from: installArguments.packagePath,
                    promotionReceipt: installArguments.promotionReceiptPath,
                    inputTopologyReceipt: installArguments.inputTopologyReceiptPath,
                    dataDirectory: installArguments.dataDirectoryPath
                )
                return
            }
            if args[0] == "current-host-promotion-review" {
                guard args.count == 4 else {
                    throw RuntimeFailure(message: "current-host-promotion-review requires candidate system, runtime proof, and new output receipt paths")
                }
                try await reviewCurrentHostPromotion(
                    candidate: args[1],
                    runtimeProof: args[2],
                    outputReceipt: args[3]
                )
                return
            }
            if args[0] == "gpu0042-host-promotion-review" {
                guard args.count == 4 else {
                    throw RuntimeFailure(message: "gpu0042-host-promotion-review requires candidate system, runtime proof, and new output receipt paths")
                }
                try await reviewGPU0042HostPromotion(
                    candidate: args[1],
                    runtimeProof: args[2],
                    outputReceipt: args[3]
                )
                return
            }
            if args[0] == "gpu0043-host-promotion-review" {
                guard args.count == 4 else {
                    throw RuntimeFailure(message: "gpu0043-host-promotion-review requires candidate system, runtime proof, and new output receipt paths")
                }
                try await reviewGPU0043HostPromotion(
                    candidate: args[1],
                    runtimeProof: args[2],
                    outputReceipt: args[3]
                )
                return
            }
            if args[0] == "system-verify" {
                guard args.count == 2 else { throw RuntimeFailure(message: "system-verify requires one managed system package") }
                let system = try ManagedAndroidSystem.load(from: URL(fileURLWithPath: args[1]))
                try emit([
                    "schema": "meomeoplayer.managed-system-verification.v1", "status": "files_verified",
                    "release": system.releaseID, "package": system.root.path,
                    "manifest_sha256": system.manifestSHA256, "engine_sha256": system.engineSHA256,
                    "scope": "Managed system file integrity and identity only; no boot or root/Google Play runtime result."
                ])
                return
            }
            if args[0] == "android-verify" {
                guard args.count == 3 else {
                    throw RuntimeFailure(message: "android-verify requires receipt and acceptance report paths")
                }
                guard let sdk = SDKDiscovery.discover() else {
                    throw RuntimeFailure(message: "The official SDK tools and debug images must be available for Android bring-up verification")
                }
                let engine = try AndroidEngineReceiptVerifier.loadVerified(
                    from: URL(fileURLWithPath: args[1]), officialSDK: sdk
                )
                let acceptance = try AndroidEngineAcceptanceVerifier.loadVerified(
                    from: URL(fileURLWithPath: args[2]), against: engine
                )
                try emit([
                    "schema": "meomeoplayer.android-engine-selection.v1", "status": "verified",
                    "engine": engine.engineURL.path, "engineSHA256": engine.engineSHA256,
                    "receipt": engine.receiptURL.path, "acceptance": acceptance.reportURL.path,
                    "scope": "Host artifact and recorded isolated Android checks; game, Store and Play Integrity support are unverified."
                ])
                return
            }
            if args[0] == "android-cleanup" {
                guard args.count == 2 else {
                    throw RuntimeFailure(message: "android-cleanup requires one smoke report path")
                }
                do {
                    let result = try await AndroidEngineSmokeCleanup.cleanup(
                        reportURL: URL(fileURLWithPath: args[1])
                    )
                    try emit(result)
                } catch {
                    // Keep failure output machine-readable for the pipeline,
                    // while the outer handler still supplies a human-readable
                    // diagnostic and a non-zero exit status.  The false claim
                    // fields are fixed constants and do not come from the
                    // untrusted report.
                    try? emitCleanupFailure(error)
                    throw error
                }
                return
            }
            let manifestURL = URL(fileURLWithPath: args[1]).standardizedFileURL
            let manifest = try NativeArtifactManifest.load(from: manifestURL)
            let root = manifestURL.deletingLastPathComponent()
            if args[0] == "verify" {
                let result = try manifest.validate(at: root)
                try emit(["status": "verified", "kind": result.kind.rawValue,
                          "engine": result.engine.path, "hashes": result.hashes,
                          "scope": "File integrity and declared provenance only; no guest boot inferred."])
            } else if args[0] == "smoke" {
                guard args.count == 3 else { throw RuntimeFailure(message: "smoke requires a report path") }
                try await smoke(manifest: manifest, root: root, reportURL: URL(fileURLWithPath: args[2]))
            } else {
                guard args.count == 3 else { throw RuntimeFailure(message: "disk-smoke requires a report path") }
                try await diskSmoke(manifest: manifest, root: root, reportURL: URL(fileURLWithPath: args[2]))
            }
        } catch {
            FileHandle.standardError.write(Data("MeoMeoRuntime: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// Stage only the guest instance side of an explicit production cutover.
    /// The returned descriptor is the handoff between this command and the
    /// external managed-system installer.  No canonical instance is changed,
    /// and no system package is installed here.
    private static func stageGuestUpgrade(
        receipt: String,
        fullBackup: String,
        currentSystem: String,
        candidateSystem: String,
        instanceID: String,
        transactionOutput: String
    ) async throws {
        guard let id = UUID(uuidString: instanceID) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt stage requires a valid instance UUID")
        }
        let paths = try [receipt, fullBackup, currentSystem, candidateSystem].map(localPath(_:))
        let transactionURL = try localPath(transactionOutput)
        let receiptURL = paths[0]
        let backupURL = paths[1]
        let currentURL = paths[2]
        let candidateURL = paths[3]
        guard FileManager.default.fileExists(atPath: receiptURL.path),
              FileManager.default.fileExists(atPath: backupURL.path),
              FileManager.default.fileExists(atPath: currentURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt requires all receipt, backup and package paths to exist")
        }
        guard !FileManager.default.fileExists(atPath: transactionURL.path) else {
            throw RuntimeFailure(message: "Refusing to replace an existing guest-upgrade transaction descriptor: \(transactionURL.path)")
        }
        for protected in [backupURL, currentURL, candidateURL] {
            guard !isWithin(transactionURL, root: protected), !isWithin(protected, root: transactionURL) else {
                throw RuntimeFailure(message: "Transaction descriptor must be outside the validated backup and managed-system package paths")
            }
        }

        let runtimeBase = canonicalApplicationSupportBase()
            .appendingPathComponent("Runtime", isDirectory: true)
        let runtime = await MainActor.run { AndroidRuntime(baseDirectory: runtimeBase) }
        // Use the persisted instance record for the exact AVD name and device
        // configuration.  Falling back to DeviceInstance(id:) would silently
        // regenerate defaults and could publish a valid backup under a
        // different guest binding.
        let store = DeviceStore()
        guard let instance = try store.load().first(where: { $0.id == id }) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt could not find the instance UUID in the local device store")
        }
        let staged = try await runtime.stageManagedGuestUpgrade(
            instance: instance,
            receiptURL: receiptURL,
            fullBackupURL: backupURL,
            currentSystemURL: currentURL,
            candidateSystemURL: candidateURL
        )
        try writeTransactionDescriptor(staged, to: transactionURL)
        try emit([
            "schema": ManagedGuestUpgradeStagedTransaction.schema,
            "status": "staged",
            "transaction_id": staged.transactionID.uuidString,
            "transaction": transactionURL.path,
            "canonical_instance": staged.canonicalInstanceURL.path,
            "source_backup": staged.sourceBackupURL.path,
            "preinstall_base_system": staged.preinstallBaseSystemURL.path,
            "candidate_source_system": staged.candidateSourceSystemURL.path,
            "installed_candidate_system": staged.installedCandidateSystemURL.path,
            "rollback_journal": staged.journalURL.path,
            "receipt_sha256": staged.receiptSHA256,
            "candidate_manifest_sha256": staged.candidateManifestSHA256,
            "next": [
                "Run system-install with candidate_source_system while all guest processes remain stopped.",
                "Pass the previous_release_paths entry returned by system-install to guest-upgrade-adopt commit.",
                "If commit fails, keep the transaction and run guest-upgrade-adopt rollback-package TRANSACTION_JSON PRESERVED_BASE_SYSTEM INSTANCE_UUID; do not delete the source backup.",
            ],
            "scope": "Guest instance staged only; package installation, guest boot and UI remain external prerequisites."
        ])
    }

    /// Commit the guest side after `system-install` has published the
    /// candidate package.  The transaction descriptor records the canonical
    /// destination from stage; the only package path supplied here is the
    /// installer-created preserved base sibling.  This prevents a private
    /// transfer package from being mistaken for the package actually installed
    /// at the canonical destination.
    private static func commitGuestUpgrade(
        transactionInput: String,
        preservedBaseSystem: String,
        instanceID: String
    ) async throws {
        guard let id = UUID(uuidString: instanceID) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt commit requires a valid instance UUID")
        }
        let transactionURL = try localPath(transactionInput)
        let preservedBaseURL = try localPath(preservedBaseSystem)
        guard FileManager.default.fileExists(atPath: transactionURL.path),
              FileManager.default.fileExists(atPath: preservedBaseURL.path) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt commit requires the transaction descriptor and installer-preserved base package")
        }
        let transaction = try loadTransactionDescriptor(from: transactionURL)
        guard transaction.instanceID == id else {
            throw RuntimeFailure(message: "The transaction descriptor is bound to a different instance UUID")
        }

        let runtimeBase = canonicalApplicationSupportBase()
            .appendingPathComponent("Runtime", isDirectory: true)
        let runtime = await MainActor.run { AndroidRuntime(baseDirectory: runtimeBase) }
        // The synchronous journal operation is deliberately cache-only. Prime
        // the bounded ownership scan before entering that MainActor call so a
        // persisted PID cannot be mistaken for an absent running guest.
        _ = try await runtime.discoverLingeringSessionsAsync()
        let store = DeviceStore()
        guard let instance = try store.load().first(where: { $0.id == id }) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt commit could not find the instance UUID in the local device store")
        }
        let committed = try await runtime.commitManagedGuestUpgrade(
            instance: instance,
            transaction: transaction,
            preservedBaseSystemURL: preservedBaseURL
        )
        try emit([
            "schema": ManagedGuestUpgradeCommitResult.schema,
            "status": committed.status,
            "transaction_id": committed.transactionID.uuidString,
            "canonical_instance": committed.canonicalInstanceURL.path,
            "retained_rollback_instance": committed.retainedRollbackInstanceURL.path,
            "rollback_journal": committed.journalURL.path,
            "candidate_manifest_sha256": committed.candidateManifestSHA256,
            "installed_candidate_system": transaction.installedCandidateSystemURL.path,
            "preserved_base_system": preservedBaseURL.path,
            "source_backup": transaction.sourceBackupURL.path,
            "scope": "Explicit staged guest adoption only; package installation was validated at its persisted canonical destination; guest boot and UI remain external prerequisites."
        ])
    }

    /// Resolve a crash journal without guessing whether the canonical move
    /// completed. Recovery may restore the old instance, but it never starts
    /// the guest or deletes the APFS backup/staged evidence.
    private static func recoverGuestUpgrade(
        transactionInput: String,
        instanceID: String
    ) async throws {
        guard let id = UUID(uuidString: instanceID) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt recover requires a valid instance UUID")
        }
        let transactionURL = try localPath(transactionInput)
        guard FileManager.default.fileExists(atPath: transactionURL.path) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt recover requires the transaction descriptor")
        }
        let transaction = try loadTransactionDescriptor(from: transactionURL)
        guard transaction.instanceID == id else {
            throw RuntimeFailure(message: "The transaction descriptor is bound to a different instance UUID")
        }
        let runtimeBase = canonicalApplicationSupportBase()
            .appendingPathComponent("Runtime", isDirectory: true)
        let runtime = await MainActor.run { AndroidRuntime(baseDirectory: runtimeBase) }
        // The synchronous journal guard reads only the verified cache;
        // refresh it before invoking the journal operation.
        _ = try await runtime.discoverLingeringSessionsAsync()
        let store = DeviceStore()
        guard let instance = try store.load().first(where: { $0.id == id }) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt recover could not find the instance UUID in the local device store")
        }
        let recovered = try await MainActor.run {
            try runtime.recoverManagedGuestUpgrade(instance: instance, transaction: transaction)
        }
        try emit([
            "schema": ManagedGuestUpgradeRecoveryResult.schema,
            "status": recovered.status,
            "transaction_id": recovered.transactionID.uuidString,
            "canonical_instance": recovered.canonicalInstanceURL.path,
            "rollback_journal": recovered.journalURL.path,
            "scope": "Explicit adoption journal recovery only; no package installation, guest boot, or userdata reset."
        ])
    }

    /// Roll back the outer managed-system package after a failed guest commit.
    /// This is a deliberately separate command so the installer coordinator
    /// can review the exact transaction and preserved sibling before moving
    /// either package. The APFS backup and transaction evidence remain.
    private static func rollbackGuestUpgradePackage(
        transactionInput: String,
        preservedBaseSystem: String,
        instanceID: String
    ) async throws {
        guard let id = UUID(uuidString: instanceID) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt rollback-package requires a valid instance UUID")
        }
        let transactionURL = try localPath(transactionInput)
        let preservedBaseURL = try localPath(preservedBaseSystem)
        guard FileManager.default.fileExists(atPath: transactionURL.path) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt rollback-package requires the transaction descriptor")
        }
        let transaction = try loadTransactionDescriptor(from: transactionURL)
        guard transaction.instanceID == id else {
            throw RuntimeFailure(message: "The transaction descriptor is bound to a different instance UUID")
        }
        let runtimeBase = canonicalApplicationSupportBase()
            .appendingPathComponent("Runtime", isDirectory: true)
        let runtime = await MainActor.run { AndroidRuntime(baseDirectory: runtimeBase) }
        // The synchronous package rollback guard reads only the verified
        // cache; refresh it before invoking the journal operation.
        _ = try await runtime.discoverLingeringSessionsAsync()
        let store = DeviceStore()
        guard let instance = try store.load().first(where: { $0.id == id }) else {
            throw RuntimeFailure(message: "guest-upgrade-adopt rollback-package could not find the instance UUID in the local device store")
        }
        let rolledBack = try await MainActor.run {
            try runtime.rollbackInstalledManagedGuestSystem(
                instance: instance,
                transaction: transaction,
                preservedBaseSystemURL: preservedBaseURL
            )
        }
        try emit([
            "schema": ManagedGuestUpgradePackageRollbackResult.schema,
            "status": rolledBack.status,
            "transaction_id": rolledBack.transactionID.uuidString,
            "restored_base_system": rolledBack.restoredBaseSystemURL.path,
            "failed_candidate_system": rolledBack.failedCandidateSystemURL.path,
            "package_rollback_journal": rolledBack.journalURL.path,
            "source_backup": transaction.sourceBackupURL.path,
            "scope": "Explicit package rollback after a failed guest adoption commit; userdata and APFS backup were retained."
        ])
    }

    private static func absoluteLocalPath(_ argument: String, label: String) throws -> URL {
        let url = URL(fileURLWithPath: argument).standardizedFileURL
        guard argument.hasPrefix("/"), url.isFileURL, url.host == nil, url.path.hasPrefix("/") else {
            throw RuntimeFailure(message: "\(label) accepts only absolute local filesystem paths")
        }
        return url
    }

    private static func localPath(_ argument: String) throws -> URL {
        try absoluteLocalPath(argument, label: "guest-upgrade-adopt")
    }

    private static func writeTransactionDescriptor(
        _ transaction: ManagedGuestUpgradeStagedTransaction,
        to destination: URL
    ) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        var parentIsDirectory = ObjCBool(false)
        guard manager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory), parentIsDirectory.boolValue else {
            throw RuntimeFailure(message: "Transaction descriptor parent does not exist: \(parent.path)")
        }
        guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.standardizedFileURL.path,
              !isSymbolicLink(parent), !isSymbolicLink(destination) else {
            throw RuntimeFailure(message: "Transaction descriptor path must not be redirected by a symbolic link")
        }
        guard !manager.fileExists(atPath: destination.path) else {
            throw RuntimeFailure(message: "Refusing to replace an existing guest-upgrade transaction descriptor: \(destination.path)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(transaction)
        let temporary = parent.appendingPathComponent(".meomeo-guest-upgrade-\(UUID().uuidString).json")
        try data.write(to: temporary, options: .atomic)
        do {
            try manager.moveItem(at: temporary, to: destination)
        } catch {
            try? manager.removeItem(at: temporary)
            throw RuntimeFailure(message: "Unable to publish transaction descriptor: \(error.localizedDescription)")
        }
    }

    private static func loadTransactionDescriptor(from url: URL) throws -> ManagedGuestUpgradeStagedTransaction {
        guard !isSymbolicLink(url) else {
            throw RuntimeFailure(message: "Transaction descriptor must not be a symbolic link")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.uint64Value <= 4 * 1024 * 1024 else {
            throw RuntimeFailure(message: "Transaction descriptor exceeds the 4 MiB bound")
        }
        do {
            return try JSONDecoder().decode(
                ManagedGuestUpgradeStagedTransaction.self,
                from: Data(contentsOf: url, options: [.mappedIfSafe])
            )
        } catch {
            throw RuntimeFailure(message: "Invalid guest-upgrade transaction descriptor: \(error.localizedDescription)")
        }
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func isWithin(_ candidate: URL, root: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath == rootPath || candidatePath.hasPrefix(prefix)
    }

    /// Review the current host promotion chain against one fully verified
    /// candidate package and one explicit native runtime proof.  The receipt
    /// is written only after an eligible review and immediately reloaded
    /// through the same acceptance boundary before success is reported.
    private static func reviewCurrentHostPromotion(
        candidate candidateArgument: String,
        runtimeProof runtimeProofArgument: String,
        outputReceipt outputReceiptArgument: String
    ) async throws {
        let candidateURL = try absoluteLocalPath(candidateArgument, label: "current-host-promotion-review candidate")
        let runtimeProofURL = try absoluteLocalPath(runtimeProofArgument, label: "current-host-promotion-review runtime proof")
        let outputReceiptURL = try absoluteLocalPath(outputReceiptArgument, label: "current-host-promotion-review output receipt")
        let candidate = try ManagedHostPromotion.PackageSnapshot.load(from: candidateURL)
        let review = try ManagedHostPromotion.reviewCurrent(
            candidate: candidate,
            runtimeProof: runtimeProofURL
        )
        guard review.eligible else {
            throw RuntimeFailure(message: "The current host promotion review is not eligible; no acceptance receipt was written.")
        }
        try ManagedHostPromotion.writeCurrentPromotionReceipt(review, to: outputReceiptURL)
        guard (try ManagedHostPromotion.loadAcceptedCurrentReviewIfApplicable(
            at: outputReceiptURL,
            for: candidate
        )) != nil else {
            throw RuntimeFailure(message: "The current host promotion receipt could not be revalidated after writing.")
        }
        try emit([
            "status": "accepted",
            "candidate": candidate.root.path,
            "candidate_manifest_sha256": candidate.manifestSHA256,
            "runtime_proof": runtimeProofURL.path,
            "receipt": outputReceiptURL.path,
            "scope": "Current host promotion review and create-only receipt publication; no package installation, guest boot, or service acceptance claim."
        ])
    }

    /// Review the GPU0042 host candidate against its strict native IOSurface
    /// proof and publish a create-only v3 receipt.  This command never starts
    /// Android, installs a package, or changes the production rollout marker.
    private static func reviewGPU0042HostPromotion(
        candidate candidateArgument: String,
        runtimeProof runtimeProofArgument: String,
        outputReceipt outputReceiptArgument: String
    ) async throws {
        let candidateURL = try absoluteLocalPath(candidateArgument, label: "gpu0042-host-promotion-review candidate")
        let runtimeProofURL = try absoluteLocalPath(runtimeProofArgument, label: "gpu0042-host-promotion-review runtime proof")
        let outputReceiptURL = try absoluteLocalPath(outputReceiptArgument, label: "gpu0042-host-promotion-review output receipt")
        let candidate = try ManagedHostPromotion.PackageSnapshot.load(from: candidateURL)
        let review = try ManagedHostPromotion.reviewGPU0042(
            candidate: candidate,
            runtimeProof: runtimeProofURL
        )
        guard review.eligible else {
            throw RuntimeFailure(message: "The GPU0042 host promotion review is not eligible; no acceptance receipt was written.")
        }
        try ManagedHostPromotion.writeGPU0042PromotionReceipt(review, to: outputReceiptURL)
        guard (try ManagedHostPromotion.loadAcceptedGPU0042ReviewIfApplicable(
            at: outputReceiptURL,
            for: candidate
        )) != nil else {
            throw RuntimeFailure(message: "The GPU0042 promotion receipt could not be revalidated after writing.")
        }
        try emit([
            "status": "accepted",
            "schema": review.schema,
            "candidate": candidate.root.path,
            "candidate_manifest_sha256": candidate.manifestSHA256,
            "backend_sha256": review.backendSHA256,
            "runtime_proof": runtimeProofURL.path,
            "receipt": outputReceiptURL.path,
            "scope": "GPU0042 host package and strict native IOSurface proof review; no package installation, guest boot, or production rollout claim."
        ])
    }

    /// Review the GPU0043 host candidate against its distinct native IOSurface
    /// proof family and publish a create-only receipt.  The command never
    /// installs a package, starts a guest, or changes the rollout marker.
    private static func reviewGPU0043HostPromotion(
        candidate candidateArgument: String,
        runtimeProof runtimeProofArgument: String,
        outputReceipt outputReceiptArgument: String
    ) async throws {
        let candidateURL = try absoluteLocalPath(candidateArgument, label: "gpu0043-host-promotion-review candidate")
        let runtimeProofURL = try absoluteLocalPath(runtimeProofArgument, label: "gpu0043-host-promotion-review runtime proof")
        let outputReceiptURL = try absoluteLocalPath(outputReceiptArgument, label: "gpu0043-host-promotion-review output receipt")
        let candidate = try ManagedHostPromotion.PackageSnapshot.load(from: candidateURL)
        let review = try ManagedHostPromotion.reviewGPU0043(
            candidate: candidate,
            runtimeProof: runtimeProofURL
        )
        guard review.eligible else {
            throw RuntimeFailure(message: "The GPU0043 host promotion review is not eligible; no acceptance receipt was written.")
        }
        try ManagedHostPromotion.writeGPU0043PromotionReceipt(review, to: outputReceiptURL)
        guard (try ManagedHostPromotion.loadAcceptedGPU0043ReviewIfApplicable(
            at: outputReceiptURL,
            for: candidate
        )) != nil else {
            throw RuntimeFailure(message: "The GPU0043 promotion receipt could not be revalidated after writing.")
        }
        try emit([
            "status": "accepted",
            "schema": review.schema,
            "candidate": candidate.root.path,
            "candidate_manifest_sha256": candidate.manifestSHA256,
            "backend_sha256": review.backendSHA256,
            "runtime_proof": runtimeProofURL.path,
            "receipt": outputReceiptURL.path,
            "scope": "GPU0043 host package and strict native IOSurface proof review; no package installation, guest boot, or production rollout claim."
        ])
    }

    /// Install one complete, locally verified managed system without opening
    /// the GUI or starting an Android process.  The installer owns all
    /// validation, staging, replacement and rollback behavior; this command
    /// only supplies the canonical destination (or one explicitly validated
    /// QA store destination) and lifecycle guards.
    private static func parseSystemInstallArguments(_ arguments: [String]) throws -> SystemInstallArguments {
        guard let packagePath = arguments.first else {
            throw RuntimeFailure(message: "system-install requires an absolute local .meomeosystem package")
        }
        _ = try absoluteLocalPath(packagePath, label: "system-install package")

        var promotionReceiptPath: String?
        var inputTopologyReceiptPath: String?
        var dataDirectoryPath: String?
        var index = 1
        while index < arguments.count {
            let option = arguments[index]
            guard option == "--promotion-receipt" || option == "--input-topology-receipt" || option == "--data-directory" else {
                throw RuntimeFailure(message: "system-install does not recognize option \(option)")
            }
            guard index + 1 < arguments.count,
                  !arguments[index + 1].hasPrefix("--") else {
                throw RuntimeFailure(message: "system-install option \(option) requires an absolute local filesystem path")
            }
            let value = arguments[index + 1]
            _ = try absoluteLocalPath(value, label: "system-install \(option)")
            switch option {
            case "--promotion-receipt":
                guard promotionReceiptPath == nil else {
                    throw RuntimeFailure(message: "system-install option --promotion-receipt may appear only once")
                }
                promotionReceiptPath = value
            case "--input-topology-receipt":
                guard inputTopologyReceiptPath == nil else {
                    throw RuntimeFailure(message: "system-install option --input-topology-receipt may appear only once")
                }
                inputTopologyReceiptPath = value
            case "--data-directory":
                guard dataDirectoryPath == nil else {
                    throw RuntimeFailure(message: "system-install option --data-directory may appear only once")
                }
                dataDirectoryPath = value
            default:
                // The guard above makes this unreachable, but retaining a
                // default keeps the switch total if an option is added later.
                throw RuntimeFailure(message: "system-install does not recognize option \(option)")
            }
            index += 2
        }
        return SystemInstallArguments(
            packagePath: packagePath,
            promotionReceiptPath: promotionReceiptPath,
            inputTopologyReceiptPath: inputTopologyReceiptPath,
            dataDirectoryPath: dataDirectoryPath
        )
    }

    private static func installSystemPackage(
        from argument: String,
        promotionReceipt receiptArgument: String?,
        inputTopologyReceipt inputTopologyReceiptArgument: String?,
        dataDirectory dataDirectoryArgument: String?
    ) async throws {
        let source = try absoluteLocalPath(argument, label: "system-install package")
        guard source.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame else {
            throw RuntimeFailure(message: "system-install requires a .meomeosystem package directory")
        }
        var sourceIsDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &sourceIsDirectory), sourceIsDirectory.boolValue else {
            throw RuntimeFailure(message: "The system package is missing or is not a directory: \(source.path)")
        }
        let promotionReceipt: URL?
        if let receiptArgument {
            let receiptURL = try absoluteLocalPath(receiptArgument, label: "system-install promotion receipt")
            promotionReceipt = receiptURL
        } else {
            promotionReceipt = nil
        }
        let inputTopologyReceipt: URL?
        if let inputTopologyReceiptArgument {
            inputTopologyReceipt = try absoluteLocalPath(
                inputTopologyReceiptArgument,
                label: "system-install --input-topology-receipt"
            )
        } else {
            inputTopologyReceipt = nil
        }

        let base: URL
        let dataDirectoryScope: String
        if let dataDirectoryArgument {
            base = try validatedSystemInstallDataDirectory(dataDirectoryArgument)
            dataDirectoryScope = "explicit data directory selected for this system-install invocation"
        } else {
            base = canonicalApplicationSupportBase()
            dataDirectoryScope = "canonical MeoMeoPlayer data directory"
        }
        let systemsDirectory = base.appendingPathComponent("Systems", isDirectory: true)
        let destination = systemsDirectory.appendingPathComponent("MeoMeoAndroid.meomeosystem", isDirectory: true)
        let runtimeBase = base.appendingPathComponent("Runtime", isDirectory: true)

        let appIsRunning = await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: "dev.meomeoplayer.emulator")
                .contains { !$0.isTerminated }
        }
        guard !appIsRunning else {
            throw RuntimeFailure(message: "Quit the running MeoMeoPlayer app before installing a managed Android system.")
        }

        let runtime = await MainActor.run {
            AndroidRuntime(baseDirectory: runtimeBase)
        }
        let lingeringSessionCount = (try await runtime.discoverLingeringSessionsAsync()).count
        guard lingeringSessionCount == 0 else {
            throw RuntimeFailure(message: "Stop Android devices in the selected data directory before installing a managed Android system (\(lingeringSessionCount) lingering session(s) found).")
        }

        let previousBefore = previousSystemBackups(in: systemsDirectory)
        let destinationExisted = FileManager.default.fileExists(atPath: destination.path)
        let installed = try ManagedAndroidSystemInstaller.install(
            from: source,
            to: destination,
            acceptedPromotionReceipt: promotionReceipt,
            acceptedInputTopologyReceipt: inputTopologyReceipt
        )
        let previousAfter = previousSystemBackups(in: systemsDirectory)
        let createdPrevious = previousAfter.subtracting(previousBefore).sorted()
        let previousReleasePreserved = !destinationExisted || !createdPrevious.isEmpty

        var result: [String: Any] = [
            "schema": "meomeoplayer.managed-system-install.v1",
            "status": "installed",
            "install_result": "verified_and_installed",
            "package": destination.path,
            "release_id": installed.releaseID,
            "package_id": installed.manifest.packageID,
            "manifest_sha256": installed.manifestSHA256,
            "engine_sha256": installed.engineSHA256,
            "previous_release_present_before_install": destinationExisted,
            "previous_release_preserved": previousReleasePreserved,
            "previous_release_paths": createdPrevious,
            "device_userdata": "untouched",
            "resolved_data_directory": base.path,
            "scope": "Managed package integrity and installation only; \(dataDirectoryScope); no guest boot, root, Google Play, Play Integrity, sign-in or service acceptance claim."
        ]
        if let promotionReceipt {
            result["promotion_receipt"] = promotionReceipt.path
        }
        if let inputTopologyReceipt {
            result["input_topology_receipt"] = inputTopologyReceipt.path
        }
        try emit(result)
    }

    /// Resolve and validate an explicitly supplied store root before the
    /// installer can create `Systems`.  Requiring the two files/directories
    /// owned by an existing MeoMeoPlayer store prevents a typo from creating a
    /// new, unrelated store and makes QA installation destination isolation
    /// observable.  Every accepted path is a real local path; a symlink at
    /// the root or at an existing store boundary is rejected rather than
    /// followed into an unknown location.
    private static func validatedSystemInstallDataDirectory(_ argument: String) throws -> URL {
        let root = try absoluteLocalPath(argument, label: "system-install data directory")
        let manager = FileManager.default
        var rootIsDirectory = ObjCBool(false)
        guard manager.fileExists(atPath: root.path, isDirectory: &rootIsDirectory), rootIsDirectory.boolValue else {
            throw RuntimeFailure(message: "system-install data directory must be an existing directory: \(root.path)")
        }
        guard !isSymbolicLink(root),
              root.resolvingSymlinksInPath().standardizedFileURL.path == root.standardizedFileURL.path else {
            throw RuntimeFailure(message: "system-install data directory must not be redirected by a symbolic link: \(root.path)")
        }

        let storeFile = root.appendingPathComponent(DeviceStore.storeFileName, isDirectory: false)
        guard !isSymbolicLink(storeFile),
              isRegularFile(storeFile) else {
            throw RuntimeFailure(message: "system-install data directory is not a valid MeoMeoPlayer store; expected a regular \(DeviceStore.storeFileName)")
        }

        let runtime = root.appendingPathComponent("Runtime", isDirectory: true)
        guard !isSymbolicLink(runtime), isDirectory(runtime) else {
            throw RuntimeFailure(message: "system-install data directory is not a valid MeoMeoPlayer store; expected a real Runtime directory")
        }

        let systems = root.appendingPathComponent("Systems", isDirectory: true)
        guard !isSymbolicLink(systems) else {
            throw RuntimeFailure(message: "system-install data directory contains an invalid Systems boundary: \(systems.path)")
        }
        if manager.fileExists(atPath: systems.path), !isDirectory(systems) {
            throw RuntimeFailure(message: "system-install data directory contains an invalid Systems boundary: \(systems.path)")
        }
        return root
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeDirectory
    }

    private static func canonicalApplicationSupportBase() -> URL {
        let manager = FileManager.default
        let applicationSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport.appendingPathComponent("MeoMeoPlayer", isDirectory: true).standardizedFileURL
    }

    private static func previousSystemBackups(in systemsDirectory: URL) -> Set<String> {
        let manager = FileManager.default
        guard manager.fileExists(atPath: systemsDirectory.path),
              let entries = try? manager.contentsOfDirectory(
                at: systemsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return Set(entries.compactMap { entry in
            let attributes = try? manager.attributesOfItem(atPath: entry.path)
            let isSymlink = (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
            guard entry.lastPathComponent.hasPrefix("MeoMeoAndroid.previous-"),
                  entry.pathExtension.caseInsensitiveCompare("meomeosystem") == .orderedSame,
                  let values = try? entry.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory == true,
                  !isSymlink
            else { return nil }
            return entry.path
        })
    }

    /// Writes only a fresh disposable overlay. The source disk stays a
    /// manifest artifact and is never a QMP write target.
    private static func diskSmoke(manifest: NativeArtifactManifest, root: URL, reportURL: URL) async throws {
        let validation = try manifest.validate(at: root)
        guard manifest.kind == .bareMetal, validation.disks.count == 1,
              validation.disks[0].role == "userdata", validation.disks[0].format == .raw,
              try validation.disks[0].url.resourceValues(forKeys: [.fileSizeKey]).fileSize == 16 * 1024 * 1024,
              let tool = validation.diskTool else {
            throw RuntimeFailure(message: "disk-smoke requires the project bare-metal fixture with one disposable userdata disk and verified diskTool")
        }
        let plan = try NativeLaunchPlan.make(manifest: manifest, artifactRoot: root,
            cpuCount: 1, memoryMiB: 256, runtimeBaseDirectory: URL(fileURLWithPath: "/tmp"), startPaused: true)
        var report: [String: Any] = ["status": "failed",
            "scope": "Disposable native qcow2 write/readback; not Android",
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "androidBootObserved": false, "artifactHashes": validation.hashes]
        var process: RunningProcess?
        var qmp: NativeQMPClient?
        var failure: Error?
        do {
            let overlay = try NativeDiskOverlay.create(from: validation.disks[0], validation: validation,
                runtimeDirectory: plan.runtimeDirectory, timeout: 10)
            report["baseSHA256Before"] = overlay.baseSHA256
            let block: [String: Any] = ["driver": "qcow2", "node-name": "cowtest",
                "file": ["driver": "file", "filename": overlay.overlayURL.path]]
            let blockJSON = String(decoding: try JSONSerialization.data(withJSONObject: block), as: UTF8.self)
            let child = try ProcessRunner.launch(executable: plan.executable,
                arguments: plan.arguments + ["-blockdev", blockJSON])
            process = child
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !FileManager.default.fileExists(atPath: plan.qmpSocket.path) {
                guard child.isRunning, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw RuntimeFailure(message: "Disk smoke QMP socket unavailable: \(child.outputSnapshot().stderrText)")
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let client = try NativeQMPClient.connect(socketPath: plan.qmpSocket, timeout: 3)
            qmp = client
            let write = try client.execute(command: "human-monitor-command", arguments: [
                "command-line": .string("qemu-io cowtest \"write -P 0xa5 4096 4096\"")], timeout: 5)
            report["writeResult"] = try JSONSerialization.jsonObject(with: write, options: [.fragmentsAllowed])
            try client.quit()
            let exitDeadline = ProcessInfo.processInfo.systemUptime + 3
            while child.isRunning && ProcessInfo.processInfo.systemUptime < exitDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard !child.isRunning else { throw RuntimeFailure(message: "Disk smoke QEMU did not quit") }
            let result = await child.result()
            guard result.succeeded else { throw RuntimeFailure(message: "Disk smoke QEMU exited: \(result.stderrText)") }
            qmp?.close(); qmp = nil
            let exported = plan.runtimeDirectory.appendingPathComponent("readback.raw")
            let converted = try await ProcessRunner.run(executable: tool, arguments: [
                "convert", "-f", "qcow2", "-O", "raw", overlay.overlayURL.path, exported.path], timeout: 10)
            guard converted.succeeded else { throw RuntimeFailure(message: "Disk readback conversion failed: \(converted.stderrText)") }
            let contents = try Data(contentsOf: exported)
            let base = try Data(contentsOf: overlay.baseURL)
            guard contents.count == base.count, contents.count >= 8192,
                  contents.subdata(in: 4096..<8192) == Data(repeating: 0xa5, count: 4096),
                  contents.prefix(4096) == base.prefix(4096),
                  contents.suffix(from: 8192) == base.suffix(from: 8192) else {
                throw RuntimeFailure(message: "Overlay write/readback changed unexpected bytes")
            }
            let after = SHA256.hash(data: base).map { String(format: "%02x", $0) }.joined()
            guard after == overlay.baseSHA256 else { throw RuntimeFailure(message: "Backing disk changed during overlay smoke") }
            report["baseSHA256After"] = after
            report["baseUnchanged"] = true
            report["writeOffset"] = 4096; report["writeLength"] = 4096
            report["writePattern"] = "a5"; report["readbackVerified"] = true
            report["exitStatus"] = result.status
            report["status"] = "passed"
        } catch { failure = error; report["error"] = error.localizedDescription }
        qmp?.close()
        if let process {
            if process.isRunning { _ = await process.terminateAndDrain(grace: 1) }
            report["processExited"] = !process.isRunning
            report["stderr"] = process.outputSnapshot().stderrText
        }
        do { try FileManager.default.removeItem(at: plan.runtimeDirectory); report["runtimeDirectoryRemoved"] = true }
        catch { report["runtimeDirectoryRemoved"] = false; if failure == nil { failure = error; report["status"] = "failed"; report["error"] = error.localizedDescription } }
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL, options: .atomic)
        try emit(report)
        if let failure { throw failure }
    }

    private static func smoke(manifest: NativeArtifactManifest, root: URL, reportURL: URL) async throws {
        guard manifest.kind == .bareMetal, manifest.disks.isEmpty, manifest.initrd == nil else {
            throw RuntimeFailure(message: "This selftest accepts only the project bare-metal payload without disks/initrd.")
        }
        let plan = try NativeLaunchPlan.make(manifest: manifest, artifactRoot: root,
            cpuCount: 1, memoryMiB: 256, runtimeBaseDirectory: URL(fileURLWithPath: "/tmp"), startPaused: true)
        var report: [String: Any] = [
            "status": "failed", "scope": "QEMU/HVF bare-metal ARM64 bring-up; not Android",
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "epoch": plan.epoch.uuidString, "engine": plan.executable.path,
            "artifactHashes": plan.artifact.hashes, "arguments": plan.arguments,
            "androidBootObserved": false, "runtimeDirectory": plan.runtimeDirectory.path
        ]
        var process: RunningProcess?
        var qmp: NativeQMPClient?
        var failure: Error?
        do {
            let child = try ProcessRunner.launch(executable: plan.executable, arguments: plan.arguments)
            process = child
            report["processID"] = child.processID
            let connectDeadline = ProcessInfo.processInfo.systemUptime + 10
            while !FileManager.default.fileExists(atPath: plan.qmpSocket.path) {
                guard child.isRunning else { throw RuntimeFailure(message: "QEMU exited before creating its QMP socket: \(child.outputSnapshot().stderrText)") }
                guard ProcessInfo.processInfo.systemUptime < connectDeadline else { throw RuntimeFailure(message: "QEMU QMP socket did not appear within 10 seconds") }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let client = try NativeQMPClient.connect(socketPath: plan.qmpSocket, timeout: 3)
            qmp = client
            let initial = try client.queryStatus()
            report["initialStatus"] = initial.status
            guard initial.running == false else { throw RuntimeFailure(message: "QEMU did not start paused") }
            try client.continue()
            let expectedUART = "MeoMeoPlayer QEMU HVF UART\n"
            let serialDeadline = ProcessInfo.processInfo.systemUptime + 10
            var serial = ""
            repeat {
                serial = (try? String(contentsOf: plan.serialLog, encoding: .utf8)) ?? ""
                if serial.contains(expectedUART) { break }
                guard child.isRunning, ProcessInfo.processInfo.systemUptime < serialDeadline else {
                    throw RuntimeFailure(message: "Guest UART did not finish: \(serial); \(child.outputSnapshot().stderrText)")
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            } while true
            report["uart"] = serial
            try client.stop()
            let stopped = try client.queryStatus()
            report["pausedStatus"] = stopped.status
            guard stopped.running == false else { throw RuntimeFailure(message: "QMP stop did not pause vCPU") }
            let bytes = try client.readPhysicalMemory(address: 0x40082000, length: 8, approvedRanges: plan.approvedPhysicalMemory)
            let expected: [UInt8] = [0x4c, 0x50, 0x4f, 0x45, 0x45, 0x4d, 0x4f, 0x4d]
            report["memoryAddress"] = "0x40082000"
            report["memoryHex"] = bytes.map { String(format: "%02x", $0) }.joined()
            guard bytes == Data(expected) else { throw RuntimeFailure(message: "Guest-written physical RAM sentinel mismatch") }
            try client.continue()
            let resumed = try client.queryStatus()
            report["resumedStatus"] = resumed.status
            guard resumed.running == true else { throw RuntimeFailure(message: "QMP cont did not resume vCPU") }
            report["events"] = client.drainEvents().map(\.name)
            try client.quit()
            let exitDeadline = ProcessInfo.processInfo.systemUptime + 3
            while child.isRunning && ProcessInfo.processInfo.systemUptime < exitDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard !child.isRunning else { throw RuntimeFailure(message: "QEMU did not exit after QMP quit") }
            let result = await child.result()
            report["exitStatus"] = result.status
            report["stderr"] = result.stderrText
            guard result.succeeded else { throw RuntimeFailure(message: "QEMU returned exit status \(result.status)") }
            report["status"] = "passed"
        } catch { failure = error; report["error"] = error.localizedDescription }

        qmp?.close()
        if let process {
            if process.isRunning { _ = await process.terminateAndDrain(grace: 1) }
            report["processExited"] = !process.isRunning
            report["stderr"] = process.outputSnapshot().stderrText
        }
        do { try FileManager.default.removeItem(at: plan.runtimeDirectory); report["runtimeDirectoryRemoved"] = true }
        catch { report["runtimeDirectoryRemoved"] = false; if failure == nil { failure = error; report["status"] = "failed"; report["error"] = error.localizedDescription } }
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try encoded.write(to: reportURL, options: .atomic)
        try emit(report)
        if let failure { throw failure }
    }

    private static func emit(_ object: [String: Any]) throws {
        var encoded = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        encoded.append(0x0a)
        FileHandle.standardOutput.write(encoded)
    }

    private static func emit<T: Encodable>(_ object: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var encoded = try encoder.encode(object)
        encoded.append(0x0a)
        FileHandle.standardOutput.write(encoded)
    }

    private static func emitCleanupFailure(_ error: Error) throws {
        let object: [String: Any] = [
            "schema": AndroidEngineSmokeCleanupResult.currentSchema,
            "status": "invalid_report",
            "error": error.localizedDescription,
            "custom_guest_built": false,
            "game_compatibility": false,
            "play_store": false,
            "play_integrity": false,
            "claims": [
                "customGuestBuilt": false,
                "game": false,
                "store": false,
                "integrity": false,
            ],
        ]
        try emit(object)
    }
}
