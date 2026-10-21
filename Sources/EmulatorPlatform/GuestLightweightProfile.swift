import CryptoKit
import Foundation
import EmulatorCore

/// The versioned runtime policy embedded in the MeoMeo Android product.
///
/// The product policy is deliberately narrower than a general package-manager
/// API.  A caller can only act on the eight explicitly reviewed AOSP user
/// surfaces in `safe_disable_user`; provider, framework, Google and root
/// packages are rejected before the first guest mutation.
public struct GuestLightweightPolicy: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.guest.lightweight-policy.v1"

    public let schema: String
    public let profile: String
    public let status: String?
    public let coreKeep: [GuestLightweightPolicyEntry]
    public let safeDisableUser: [GuestLightweightPolicyEntry]
    public let runtimeProfile: GuestLightweightRuntimePolicy

    public init(
        schema: String = GuestLightweightPolicy.currentSchema,
        profile: String,
        status: String? = nil,
        coreKeep: [GuestLightweightPolicyEntry],
        safeDisableUser: [GuestLightweightPolicyEntry],
        runtimeProfile: GuestLightweightRuntimePolicy = .managedGuestDefault
    ) {
        self.schema = schema
        self.profile = profile
        self.status = status
        self.coreKeep = coreKeep
        self.safeDisableUser = safeDisableUser
        self.runtimeProfile = runtimeProfile
    }

    public static func load(data: Data) throws -> GuestLightweightPolicy {
        do {
            let policy = try JSONDecoder().decode(GuestLightweightPolicy.self, from: data)
            try policy.validate()
            return policy
        } catch let error as GuestLightweightProfileError {
            throw error
        } catch {
            throw GuestLightweightProfileError.invalidPolicy(error.localizedDescription)
        }
    }

    public func validate() throws {
        guard schema == Self.currentSchema else {
            throw GuestLightweightProfileError.invalidPolicy(
                "unsupported schema \(schema)"
            )
        }
        guard !profile.isEmpty else {
            throw GuestLightweightProfileError.invalidPolicy("profile is empty")
        }
        try runtimeProfile.validate()

        let protected = Set(coreKeep.flatMap(\.packageNames))
        let candidates = safeDisableUser.flatMap(\.packageNames)
        let candidateSet = Set(candidates)
        guard candidates.count == Self.canonicalSafePackages.count,
              candidateSet == Self.canonicalSafePackages else {
            throw GuestLightweightProfileError.invalidPolicy(
                "safe_disable_user must contain exactly the eight reviewed AOSP user packages"
            )
        }
        guard candidateSet.isDisjoint(with: protected) else {
            let overlap = candidateSet.intersection(protected).sorted().joined(separator: ", ")
            throw GuestLightweightProfileError.invalidPolicy(
                "safe_disable_user overlaps core_keep: \(overlap)"
            )
        }
        for package in protected.union(candidateSet) {
            guard Self.isValidPackageName(package) else {
                throw GuestLightweightProfileError.invalidPolicy(
                    "invalid Android package name \(package)"
                )
            }
        }
    }

    public var safePackageNames: [String] {
        safeDisableUser.flatMap(\.packageNames).sorted()
    }

    public var protectedPackageNames: Set<String> {
        Set(coreKeep.flatMap(\.packageNames))
    }

    public static let canonicalSafePackages: Set<String> = [
        "com.android.browser",
        "com.android.calendar",
        "com.android.camera2",
        "com.android.contacts",
        "com.android.dreams.basic",
        "com.android.email",
        "com.android.gallery3d",
        "com.android.music"
    ]

    private static func isValidPackageName(_ value: String) -> Bool {
        value.range(
            of: "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+$",
            options: .regularExpression
        ) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case profile
        case status
        case coreKeep = "core_keep"
        case safeDisableUser = "safe_disable_user"
        case runtimeProfile = "runtime_profile"
    }
}

public struct GuestLightweightPolicyEntry: Codable, Equatable, Sendable {
    public let kind: String?
    public let buildModules: [String]
    public let packageNames: [String]
    public let protectedDependencies: [String]
    public let reason: String?

    public init(
        kind: String? = nil,
        buildModules: [String] = [],
        packageNames: [String],
        protectedDependencies: [String] = [],
        reason: String? = nil
    ) {
        self.kind = kind
        self.buildModules = buildModules
        self.packageNames = packageNames
        self.protectedDependencies = protectedDependencies
        self.reason = reason
    }

    /// Product policy entries intentionally keep the source document compact:
    /// `core_keep` records the packages that must remain present, so it does
    /// not need to repeat build-module or protected-dependency metadata for
    /// every entry.  Decode those fields as optional while retaining the
    /// stricter shape for `safe_disable_user` in `GuestLightweightPolicy`'s
    /// validation.  This also keeps older v1 policies readable when an
    /// optional annotation is added later.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decodeIfPresent(String.self, forKey: .kind)
        buildModules = try values.decodeIfPresent([String].self, forKey: .buildModules) ?? []
        packageNames = try values.decode([String].self, forKey: .packageNames)
        protectedDependencies = try values.decodeIfPresent([String].self, forKey: .protectedDependencies) ?? []
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case buildModules = "build_modules"
        case packageNames = "package_names"
        case protectedDependencies = "protected_dependencies"
        case reason
    }
}

public struct GuestLightweightRuntimePolicy: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.guest.lightweight-runtime.v1"

    public let schema: String
    public let defaultForManagedGuest: Bool
    public let explicitOptInForExternalGuest: Bool
    public let operation: String
    public let restoration: String
    public let receiptSchema: String

    public static let managedGuestDefault = GuestLightweightRuntimePolicy(
        schema: currentSchema,
        defaultForManagedGuest: true,
        explicitOptInForExternalGuest: true,
        operation: "disable-user-only",
        restoration: "receipt-only",
        receiptSchema: GuestLightweightProfileReceipt.currentSchema
    )

    public init(
        schema: String = GuestLightweightRuntimePolicy.currentSchema,
        defaultForManagedGuest: Bool,
        explicitOptInForExternalGuest: Bool,
        operation: String,
        restoration: String,
        receiptSchema: String = GuestLightweightProfileReceipt.currentSchema
    ) {
        self.schema = schema
        self.defaultForManagedGuest = defaultForManagedGuest
        self.explicitOptInForExternalGuest = explicitOptInForExternalGuest
        self.operation = operation
        self.restoration = restoration
        self.receiptSchema = receiptSchema
    }

    fileprivate func validate() throws {
        guard schema == Self.currentSchema,
              defaultForManagedGuest,
              explicitOptInForExternalGuest,
              operation == "disable-user-only",
              restoration == "receipt-only",
              receiptSchema == GuestLightweightProfileReceipt.currentSchema
        else {
            throw GuestLightweightProfileError.invalidPolicy(
                "runtime_profile is not the supported reversible user-only profile"
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case defaultForManagedGuest = "default_for_managed_guest"
        case explicitOptInForExternalGuest = "explicit_opt_in_for_external_guest"
        case operation
        case restoration
        case receiptSchema = "receipt_schema"
    }
}

public enum GuestLightweightRuntimeAuthorization: Sendable {
    case managedGuestDefault
    case explicitExternalOptIn
}

public enum GuestLightweightPackageState: String, Codable, Equatable, Sendable {
    case notInstalled = "not_installed"
    case enabled
    case disabled
}

public struct GuestLightweightPackageObservation: Codable, Equatable, Sendable {
    public let packageName: String
    public let state: GuestLightweightPackageState

    public init(packageName: String, state: GuestLightweightPackageState) {
        self.packageName = packageName
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case packageName = "package_name"
        case state
    }
}

public enum GuestLightweightReceiptStatus: String, Codable, Equatable, Sendable {
    case applied
    case restored
    case failed
    case restoreFailed = "restore_failed"
}

/// Host-owned, per-instance receipt. It records the observed state before the
/// mutation and the exact packages changed by this helper. Restoration never
/// derives a package list from the current policy; it uses `changedPackages`
/// from this receipt only.
public struct GuestLightweightProfileReceipt: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.guest.lightweight-receipt.v1"

    public let schema: String
    public let instanceID: UUID
    public let serial: String
    public let policySchema: String
    public let policyProfile: String
    public let policySHA256: String
    public let bootID: String
    public let status: GuestLightweightReceiptStatus
    public let createdAt: String
    public let updatedAt: String
    public let before: [GuestLightweightPackageObservation]
    public let after: [GuestLightweightPackageObservation]
    public let changedPackages: [String]
    public let errorMessage: String?
    public let rollbackErrors: [String]

    public init(
        instanceID: UUID,
        serial: String,
        policySchema: String,
        policyProfile: String,
        policySHA256: String,
        bootID: String,
        status: GuestLightweightReceiptStatus,
        createdAt: String,
        updatedAt: String,
        before: [GuestLightweightPackageObservation],
        after: [GuestLightweightPackageObservation],
        changedPackages: [String],
        errorMessage: String? = nil,
        rollbackErrors: [String] = []
    ) {
        self.schema = Self.currentSchema
        self.instanceID = instanceID
        self.serial = serial
        self.policySchema = policySchema
        self.policyProfile = policyProfile
        self.policySHA256 = policySHA256
        self.bootID = bootID
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.before = before
        self.after = after
        self.changedPackages = changedPackages
        self.errorMessage = errorMessage
        self.rollbackErrors = rollbackErrors
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case instanceID = "instance_id"
        case serial
        case policySchema = "policy_schema"
        case policyProfile = "policy_profile"
        case policySHA256 = "policy_sha256"
        case bootID = "boot_id"
        case status
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case before
        case after
        case changedPackages = "changed_packages"
        case errorMessage = "error_message"
        case rollbackErrors = "rollback_errors"
    }
}

public struct GuestLightweightApplyResult: Equatable, Sendable {
    public let receipt: GuestLightweightProfileReceipt
    public let changedPackages: [String]
    public let alreadyApplied: Bool

    public init(
        receipt: GuestLightweightProfileReceipt,
        changedPackages: [String],
        alreadyApplied: Bool
    ) {
        self.receipt = receipt
        self.changedPackages = changedPackages
        self.alreadyApplied = alreadyApplied
    }
}

public struct GuestLightweightRestoreResult: Equatable, Sendable {
    public let receipt: GuestLightweightProfileReceipt
    public let restoredPackages: [String]

    public init(receipt: GuestLightweightProfileReceipt, restoredPackages: [String]) {
        self.receipt = receipt
        self.restoredPackages = restoredPackages
    }
}

public enum GuestLightweightProfileError: LocalizedError, Equatable, Sendable {
    case invalidPolicy(String)
    case runtimeProfileNotAuthorized
    case sessionFenceMissing
    case sessionFenceMismatch(expected: UUID, actual: UUID?)
    case receiptInvalid(URL, String)
    case receiptConflict(URL, String)
    case receiptStateDrift(package: String, expected: GuestLightweightPackageState, actual: GuestLightweightPackageState)
    case packageStateUnavailable(package: String, detail: String)
    case verificationFailed(package: String, operation: String, expected: GuestLightweightPackageState, actual: GuestLightweightPackageState)
    case transactionFailed(operation: String, changedPackages: [String], rollbackErrors: [String])
    case receiptWriteFailed(URL, String)
    case metricsInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPolicy(let detail):
            return "The lightweight Android policy is invalid: \(detail)."
        case .runtimeProfileNotAuthorized:
            return "The guest lightweight runtime profile is not authorized for this guest."
        case .sessionFenceMissing:
            return "The guest session fence is missing; refusing to mutate an unfenced Android guest."
        case .sessionFenceMismatch(let expected, let actual):
            return "The Android session fence belongs to \(actual?.uuidString ?? "an unknown instance"), not the requested instance \(expected.uuidString)."
        case .receiptInvalid(let url, let detail):
            return "The lightweight profile receipt is invalid at \(url.path): \(detail)."
        case .receiptConflict(let url, let detail):
            return "The lightweight profile receipt at \(url.path) blocks this operation: \(detail)."
        case .receiptStateDrift(let package, let expected, let actual):
            return "Package \(package) drifted from the recorded lightweight state (expected \(expected.rawValue), found \(actual.rawValue))."
        case .packageStateUnavailable(let package, let detail):
            return "Could not determine the enabled state of \(package): \(detail)."
        case .verificationFailed(let package, let operation, let expected, let actual):
            return "Package \(package) did not confirm \(operation) (expected \(expected.rawValue), found \(actual.rawValue))."
        case .transactionFailed(let operation, let changed, let rollbackErrors):
            let changedText = changed.isEmpty ? "none" : changed.joined(separator: ", ")
            let rollbackText = rollbackErrors.isEmpty ? "rollback completed" : rollbackErrors.joined(separator: " | ")
            return "Lightweight profile \(operation) failed after changing [\(changedText)]; \(rollbackText)."
        case .receiptWriteFailed(let url, let detail):
            return "The guest change could not be recorded atomically at \(url.path): \(detail)."
        case .metricsInvalid(let detail):
            return "The lightweight metrics artifact is invalid: \(detail)."
        }
    }
}

/// A reversible, user-only runtime profile. Construction and policy loading
/// are read-only. `apply` and `restore` are the only methods that mutate a
/// guest, and both require the ADB client's captured session fence.
public struct GuestLightweightProfile: Sendable {
    public static let defaultGuestPolicyPath = "/product/etc/meomeo/lightweight-policy.json"
    public static let receiptFilename = "lightweight-profile.v1.json"

    public let policy: GuestLightweightPolicy
    public let receiptDirectory: URL
    public let policySHA256: String

    private let policyData: Data

    public init(policyData: Data, receiptDirectory: URL) throws {
        let policy = try GuestLightweightPolicy.load(data: policyData)
        self.policy = policy
        self.receiptDirectory = receiptDirectory.standardizedFileURL
        self.policyData = policyData
        self.policySHA256 = GuestLightweightProfile.sha256(policyData)
    }

    public init(policy: GuestLightweightPolicy, receiptDirectory: URL) throws {
        let encoder: JSONEncoder = {
            let value = JSONEncoder()
            value.outputFormatting = [.sortedKeys]
            return value
        }()
        let data = try encoder.encode(policy)
        try self.init(policyData: data, receiptDirectory: receiptDirectory)
    }

    public static func load(policyURL: URL, receiptDirectory: URL) throws -> GuestLightweightProfile {
        let data = try Data(contentsOf: policyURL, options: [.mappedIfSafe])
        return try GuestLightweightProfile(policyData: data, receiptDirectory: receiptDirectory)
    }

    public static func load(
        from client: ADBClient,
        receiptDirectory: URL,
        guestPolicyPath: String = GuestLightweightProfile.defaultGuestPolicyPath
    ) async throws -> GuestLightweightProfile {
        let data = try await client.readRemoteFile(guestPolicyPath, maxBytes: 512 * 1024)
        return try GuestLightweightProfile(policyData: data, receiptDirectory: receiptDirectory)
    }

    /// Apply the reviewed profile to user 0. The operation is idempotent while
    /// its active receipt still matches the guest. A receipt state drift is an
    /// error rather than permission to overwrite a user's later choice.
    public func apply(
        to client: ADBClient,
        instanceID: UUID,
        authorization: GuestLightweightRuntimeAuthorization = .managedGuestDefault
    ) async throws -> GuestLightweightApplyResult {
        try authorize(authorization)
        let receiptURL = try prepareReceiptURL(for: instanceID)
        if let existing = try loadReceiptIfPresent(at: receiptURL) {
            guard existing.policySHA256 == policySHA256,
                  existing.policySchema == policy.schema,
                  existing.policyProfile == policy.profile else {
                throw GuestLightweightProfileError.receiptConflict(
                    receiptURL,
                    "the receipt belongs to a different policy"
                )
            }
            switch existing.status {
            case .applied:
                let fence = try await captureFence(client, instanceID: instanceID)
                let current = try await inspect(client: client)
                try await verifyFence(fence, client: client)
                for package in existing.changedPackages {
                    guard let state = current[package] else {
                        throw GuestLightweightProfileError.packageStateUnavailable(
                            package: package,
                            detail: "the package was absent from the package-manager result"
                        )
                    }
                    guard state == .disabled else {
                        throw GuestLightweightProfileError.receiptStateDrift(
                            package: package,
                            expected: .disabled,
                            actual: state
                        )
                    }
                }
                return GuestLightweightApplyResult(
                    receipt: existing,
                    changedPackages: existing.changedPackages,
                    alreadyApplied: true
                )
            case .restored:
                break
            case .failed, .restoreFailed:
                throw GuestLightweightProfileError.receiptConflict(
                    receiptURL,
                    "the previous transaction is \(existing.status.rawValue); inspect or restore it before applying again"
                )
            }
        }

        let fence = try await captureFence(client, instanceID: instanceID)
        let bootID = try await client.bootID()
        let beforeMap = try await inspect(client: client)
        let before = observations(from: beforeMap)
        var changed: [String] = []
        do {
            for package in policy.safePackageNames {
                guard beforeMap[package] == .enabled else { continue }
                try await verifyFence(fence, client: client)
                _ = try await client.shell(["pm", "disable-user", "--user", "0", package], maxOutputBytes: 64 * 1024)
                let state = try await inspectSingle(package: package, client: client)
                guard state == .disabled else {
                    throw GuestLightweightProfileError.verificationFailed(
                        package: package,
                        operation: "disable",
                        expected: .disabled,
                        actual: state
                    )
                }
                changed.append(package)
            }
            try await verifyFence(fence, client: client)
            let afterMap = try await inspect(client: client)
            let after = observations(from: afterMap)
            let now = Self.timestamp()
            let receipt = GuestLightweightProfileReceipt(
                instanceID: instanceID,
                serial: client.serial,
                policySchema: policy.schema,
                policyProfile: policy.profile,
                policySHA256: policySHA256,
                bootID: bootID,
                status: .applied,
                createdAt: now,
                updatedAt: now,
                before: before,
                after: after,
                changedPackages: changed.sorted()
            )
            try writeAndVerify(receipt, at: receiptURL)
            return GuestLightweightApplyResult(
                receipt: receipt,
                changedPackages: receipt.changedPackages,
                alreadyApplied: false
            )
        } catch {
            let rollbackErrors = await rollbackEnabled(
                packages: changed.reversed(),
                client: client,
                fence: fence
            )
            let afterMap = (try? await inspect(client: client)) ?? [:]
            let after = observations(from: afterMap)
            let now = Self.timestamp()
            let failedReceipt = GuestLightweightProfileReceipt(
                instanceID: instanceID,
                serial: client.serial,
                policySchema: policy.schema,
                policyProfile: policy.profile,
                policySHA256: policySHA256,
                bootID: bootID,
                status: .failed,
                createdAt: now,
                updatedAt: now,
                before: before,
                after: after,
                changedPackages: changed.sorted(),
                errorMessage: String(describing: error),
                rollbackErrors: rollbackErrors
            )
            var receiptErrors = rollbackErrors
            do {
                try writeAndVerify(failedReceipt, at: receiptURL)
            } catch {
                receiptErrors.append("failed receipt: \(error.localizedDescription)")
            }
            throw GuestLightweightProfileError.transactionFailed(
                operation: "apply",
                changedPackages: changed,
                rollbackErrors: receiptErrors
            )
        }
    }

    /// Restore only the packages that this instance's active receipt says this
    /// helper changed. Packages disabled before the receipt are never enabled.
    public func restore(
        from client: ADBClient,
        instanceID: UUID
    ) async throws -> GuestLightweightRestoreResult {
        let receiptURL = try prepareReceiptURL(for: instanceID)
        guard let receipt = try loadReceiptIfPresent(at: receiptURL) else {
            throw GuestLightweightProfileError.receiptInvalid(receiptURL, "no receipt exists for this instance")
        }
        guard receipt.policySHA256 == policySHA256,
              receipt.policySchema == policy.schema,
              receipt.policyProfile == policy.profile else {
            throw GuestLightweightProfileError.receiptConflict(
                receiptURL,
                "the receipt belongs to a different policy"
            )
        }
        guard receipt.status == .applied || receipt.status == .restoreFailed else {
            throw GuestLightweightProfileError.receiptConflict(
                receiptURL,
                "there is no active applied profile to restore"
            )
        }

        let beforeByPackage = Dictionary(uniqueKeysWithValues: receipt.before.map { ($0.packageName, $0.state) })
        let fence = try await captureFence(client, instanceID: instanceID)
        let current = try await inspect(client: client)
        var restored: [String] = []
        do {
            for package in receipt.changedPackages.sorted() {
                guard policy.safePackageNames.contains(package),
                      policy.protectedPackageNames.contains(package) == false else {
                    throw GuestLightweightProfileError.invalidPolicy(
                        "receipt contains a package outside the safe user-only set: \(package)"
                    )
                }
                guard beforeByPackage[package] == .enabled else {
                    throw GuestLightweightProfileError.receiptInvalid(
                        receiptURL,
                        "changed package \(package) did not record an enabled before-state"
                    )
                }
                guard let state = current[package] else {
                    throw GuestLightweightProfileError.packageStateUnavailable(
                        package: package,
                        detail: "the package was absent from the package-manager result"
                    )
                }
                if state == .enabled { continue }
                guard state == .disabled else {
                    throw GuestLightweightProfileError.verificationFailed(
                        package: package,
                        operation: "restore",
                        expected: .disabled,
                        actual: state
                    )
                }
                try await verifyFence(fence, client: client)
                _ = try await client.shell(["pm", "enable", "--user", "0", package], maxOutputBytes: 64 * 1024)
                let afterState = try await inspectSingle(package: package, client: client)
                guard afterState == .enabled else {
                    throw GuestLightweightProfileError.verificationFailed(
                        package: package,
                        operation: "restore",
                        expected: .enabled,
                        actual: afterState
                    )
                }
                restored.append(package)
            }
            try await verifyFence(fence, client: client)
            let afterMap = try await inspect(client: client)
            let now = Self.timestamp()
            let restoredReceipt = GuestLightweightProfileReceipt(
                instanceID: receipt.instanceID,
                serial: receipt.serial,
                policySchema: receipt.policySchema,
                policyProfile: receipt.policyProfile,
                policySHA256: receipt.policySHA256,
                bootID: receipt.bootID,
                status: .restored,
                createdAt: receipt.createdAt,
                updatedAt: now,
                before: receipt.before,
                after: observations(from: afterMap),
                changedPackages: receipt.changedPackages
            )
            try writeAndVerify(restoredReceipt, at: receiptURL)
            return GuestLightweightRestoreResult(
                receipt: restoredReceipt,
                restoredPackages: restored.sorted()
            )
        } catch {
            let rollbackErrors = await rollbackDisabled(
                packages: restored.reversed(),
                client: client,
                fence: fence
            )
            let afterMap = (try? await inspect(client: client)) ?? [:]
            let now = Self.timestamp()
            let failedReceipt = GuestLightweightProfileReceipt(
                instanceID: receipt.instanceID,
                serial: receipt.serial,
                policySchema: receipt.policySchema,
                policyProfile: receipt.policyProfile,
                policySHA256: receipt.policySHA256,
                bootID: receipt.bootID,
                status: .restoreFailed,
                createdAt: receipt.createdAt,
                updatedAt: now,
                before: receipt.before,
                after: observations(from: afterMap),
                changedPackages: receipt.changedPackages,
                errorMessage: String(describing: error),
                rollbackErrors: rollbackErrors
            )
            var receiptErrors = rollbackErrors
            do {
                try writeAndVerify(failedReceipt, at: receiptURL)
            } catch {
                receiptErrors.append("failed receipt: \(error.localizedDescription)")
            }
            throw GuestLightweightProfileError.transactionFailed(
                operation: "restore",
                changedPackages: restored,
                rollbackErrors: receiptErrors
            )
        }
    }

    private func authorize(_ authorization: GuestLightweightRuntimeAuthorization) throws {
        switch authorization {
        case .managedGuestDefault:
            guard policy.runtimeProfile.defaultForManagedGuest else {
                throw GuestLightweightProfileError.runtimeProfileNotAuthorized
            }
        case .explicitExternalOptIn:
            guard policy.runtimeProfile.explicitOptInForExternalGuest else {
                throw GuestLightweightProfileError.runtimeProfileNotAuthorized
            }
        }
    }

    private func captureFence(_ client: ADBClient, instanceID: UUID) async throws -> ADBSessionFenceSnapshot {
        let snapshot = await client.managedRootReadinessFenceSnapshot()
        guard let fence = snapshot.fence else {
            throw GuestLightweightProfileError.sessionFenceMissing
        }
        guard fence.instanceID == instanceID else {
            throw GuestLightweightProfileError.sessionFenceMismatch(
                expected: instanceID,
                actual: fence.instanceID
            )
        }
        try await client.verifyManagedRootReadinessFence(snapshot)
        return snapshot
    }

    private func verifyFence(_ fence: ADBSessionFenceSnapshot, client: ADBClient) async throws {
        do {
            try await client.verifyManagedRootReadinessFence(fence)
        } catch {
            throw error
        }
    }

    private func inspect(client: ADBClient) async throws -> [String: GuestLightweightPackageState] {
        let installed = try await packageSet(client: client, arguments: ["pm", "list", "packages", "--user", "0"])
        let enabled = try await packageSet(client: client, arguments: ["pm", "list", "packages", "--user", "0", "-e"])
        let disabled = try await packageSet(client: client, arguments: ["pm", "list", "packages", "--user", "0", "-d"])
        let system = try await packageSet(client: client, arguments: ["pm", "list", "packages", "--user", "0", "-s"])
        var result: [String: GuestLightweightPackageState] = [:]
        for package in policy.safePackageNames {
            guard installed.contains(package) else {
                result[package] = .notInstalled
                continue
            }
            guard system.contains(package) else {
                throw GuestLightweightProfileError.packageStateUnavailable(
                    package: package,
                    detail: "the package is installed but is not flagged as a system package; refusing to disable a user-installed replacement"
                )
            }
            if enabled.contains(package), disabled.contains(package) {
                throw GuestLightweightProfileError.packageStateUnavailable(
                    package: package,
                    detail: "pm reported the package as both enabled and disabled"
                )
            }
            guard enabled.contains(package) || disabled.contains(package) else {
                throw GuestLightweightProfileError.packageStateUnavailable(
                    package: package,
                    detail: "pm reported the package as installed but neither enabled nor disabled"
                )
            }
            result[package] = enabled.contains(package) ? .enabled : .disabled
        }
        return result
    }

    private func inspectSingle(
        package: String,
        client: ADBClient
    ) async throws -> GuestLightweightPackageState {
        guard policy.safePackageNames.contains(package) else {
            throw GuestLightweightProfileError.invalidPolicy(
                "attempted to inspect a package outside safe_disable_user: \(package)"
            )
        }
        return try await inspect(client: client)[package].unwrap(or: GuestLightweightProfileError.packageStateUnavailable(
            package: package,
            detail: "package state was not returned"
        ))
    }

    private func packageSet(client: ADBClient, arguments: [String]) async throws -> Set<String> {
        let output = try await client.shell(arguments, maxOutputBytes: 2 * 1_048_576)
        return Set(output.split(whereSeparator: \.isNewline).compactMap { line in
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { return nil }
            let package = String(value.dropFirst("package:".count))
            return package.isEmpty ? nil : package
        })
    }

    private func observations(from states: [String: GuestLightweightPackageState]) -> [GuestLightweightPackageObservation] {
        states.keys.sorted().compactMap { package in
            states[package].map { GuestLightweightPackageObservation(packageName: package, state: $0) }
        }
    }

    private func rollbackEnabled(
        packages: ReversedCollection<[String]>,
        client: ADBClient,
        fence: ADBSessionFenceSnapshot
    ) async -> [String] {
        var errors: [String] = []
        for package in packages {
            do {
                try await verifyFence(fence, client: client)
                _ = try await client.shell(["pm", "enable", "--user", "0", package], maxOutputBytes: 64 * 1024)
                let state = try await inspectSingle(package: package, client: client)
                guard state == .enabled else {
                    errors.append("rollback enable \(package) returned \(state.rawValue)")
                    continue
                }
            } catch {
                errors.append("rollback enable \(package): \(error.localizedDescription)")
            }
        }
        return errors
    }

    private func rollbackDisabled(
        packages: ReversedCollection<[String]>,
        client: ADBClient,
        fence: ADBSessionFenceSnapshot
    ) async -> [String] {
        var errors: [String] = []
        for package in packages {
            do {
                try await verifyFence(fence, client: client)
                _ = try await client.shell(["pm", "disable-user", "--user", "0", package], maxOutputBytes: 64 * 1024)
                let state = try await inspectSingle(package: package, client: client)
                guard state == .disabled else {
                    errors.append("rollback disable \(package) returned \(state.rawValue)")
                    continue
                }
            } catch {
                errors.append("rollback disable \(package): \(error.localizedDescription)")
            }
        }
        return errors
    }

    private func prepareReceiptURL(for instanceID: UUID) throws -> URL {
        let manager = FileManager.default
        let base = receiptDirectory.standardizedFileURL
        try rejectSymlink(at: base, manager: manager)
        try manager.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let instanceDirectory = base.appendingPathComponent(instanceID.uuidString, isDirectory: true)
        try rejectSymlink(at: instanceDirectory, manager: manager)
        try manager.createDirectory(at: instanceDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return instanceDirectory.appendingPathComponent(Self.receiptFilename, isDirectory: false)
    }

    private func loadReceiptIfPresent(at url: URL) throws -> GuestLightweightProfileReceipt? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return nil }
        try rejectSymlink(at: url, manager: manager)
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw GuestLightweightProfileError.receiptInvalid(url, "receipt is not a regular file")
        }
        do {
            let receipt = try JSONDecoder().decode(
                GuestLightweightProfileReceipt.self,
                from: Data(contentsOf: url, options: [.mappedIfSafe])
            )
            guard receipt.schema == GuestLightweightProfileReceipt.currentSchema else {
                throw GuestLightweightProfileError.receiptInvalid(url, "unsupported receipt schema")
            }
            return receipt
        } catch let error as GuestLightweightProfileError {
            throw error
        } catch {
            throw GuestLightweightProfileError.receiptInvalid(url, error.localizedDescription)
        }
    }

    private func writeAndVerify(_ receipt: GuestLightweightProfileReceipt, at url: URL) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(receipt).write(to: url, options: [.atomic])
            guard let written = try loadReceiptIfPresent(at: url), written == receipt else {
                throw GuestLightweightProfileError.receiptInvalid(url, "atomic write verification did not match")
            }
        } catch let error as GuestLightweightProfileError {
            throw error
        } catch {
            throw GuestLightweightProfileError.receiptWriteFailed(url, error.localizedDescription)
        }
    }

    private func rejectSymlink(at url: URL, manager: FileManager) throws {
        guard let attributes = try? manager.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeSymbolicLink else { return }
        throw GuestLightweightProfileError.receiptInvalid(url, "receipt path is a symbolic link")
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private extension Optional {
    func unwrap(or error: @autoclosure () -> Error) throws -> Wrapped {
        guard let value = self else { throw error() }
        return value
    }
}

public enum GuestLightweightMetricsPhase: String, Codable, Sendable {
    case before
    case after
    case idle
}

public struct GuestLightweightCPUSample: Codable, Equatable, Sendable {
    public let process: String
    public let percent: Double?
    public let pid: Int32?
    public let raw: String

    public init(process: String, percent: Double?, pid: Int32?, raw: String) {
        self.process = process
        self.percent = percent
        self.pid = pid
        self.raw = raw
    }
}

/// A measured guest snapshot. It intentionally records observations only; it
/// never calls a task killer, force-stops apps, compiles everything or changes
/// `ro.config.low_ram`. The artifact must be compared before/after under the
/// same workload before making any performance claim.
public struct GuestLightweightMetricsArtifact: Codable, Equatable, Sendable {
    public static let currentSchema = "meomeoplayer.guest.lightweight-metrics.v1"

    public let schema: String
    public let instanceID: UUID
    public let serial: String
    public let bootID: String
    public let phase: GuestLightweightMetricsPhase
    public let capturedAt: String
    public let settleSeconds: Double
    public let memTotalKB: Int?
    public let memAvailableKB: Int?
    public let totalPSSKB: Int?
    public let cpuSource: String
    public let cpuSamples: [GuestLightweightCPUSample]

    public init(
        instanceID: UUID,
        serial: String,
        bootID: String,
        phase: GuestLightweightMetricsPhase,
        capturedAt: String,
        settleSeconds: Double,
        memTotalKB: Int?,
        memAvailableKB: Int?,
        totalPSSKB: Int?,
        cpuSource: String,
        cpuSamples: [GuestLightweightCPUSample]
    ) {
        self.schema = Self.currentSchema
        self.instanceID = instanceID
        self.serial = serial
        self.bootID = bootID
        self.phase = phase
        self.capturedAt = capturedAt
        self.settleSeconds = settleSeconds
        self.memTotalKB = memTotalKB
        self.memAvailableKB = memAvailableKB
        self.totalPSSKB = totalPSSKB
        self.cpuSource = cpuSource
        self.cpuSamples = cpuSamples
    }
}

public extension GuestLightweightProfile {
    /// Capture an idle guest artifact for before/after comparison. `phase` is
    /// supplied by the caller so the helper cannot confuse a baseline with an
    /// after-profile measurement. The default settle period follows the
    /// policy's 60-second idle acceptance window.
    func collectMetrics(
        from client: ADBClient,
        instanceID: UUID,
        phase: GuestLightweightMetricsPhase,
        settleSeconds: Double = 60
    ) async throws -> GuestLightweightMetricsArtifact {
        guard settleSeconds >= 0, settleSeconds.isFinite, settleSeconds <= 3_600 else {
            throw GuestLightweightProfileError.metricsInvalid("settleSeconds must be between 0 and 3600")
        }
        let fence = try await captureMetricsFence(client, instanceID: instanceID)
        if settleSeconds > 0 {
            try await Task.sleep(nanoseconds: UInt64((settleSeconds * 1_000_000_000).rounded()))
        }
        try await client.verifyManagedRootReadinessFence(fence)
        let meminfo = try await client.shell(["cat", "/proc/meminfo"], maxOutputBytes: 256 * 1024)
        let dumpsysMeminfo = try await client.shell(["dumpsys", "meminfo"], maxOutputBytes: 4 * 1_048_576)
        let cpuinfo = try await client.shell(["dumpsys", "cpuinfo", "-c", "5"], maxOutputBytes: 512 * 1024)
        try await client.verifyManagedRootReadinessFence(fence)
        let bootID = try await client.bootID()
        let artifact = GuestLightweightMetricsArtifact(
            instanceID: instanceID,
            serial: client.serial,
            bootID: bootID,
            phase: phase,
            capturedAt: ISO8601DateFormatter().string(from: Date()),
            settleSeconds: settleSeconds,
            memTotalKB: Self.metricValue(named: "MemTotal", in: meminfo),
            memAvailableKB: Self.metricValue(named: "MemAvailable", in: meminfo),
            totalPSSKB: Self.totalPSS(in: dumpsysMeminfo),
            cpuSource: "adb shell dumpsys cpuinfo -c 5",
            cpuSamples: Self.cpuSamples(from: cpuinfo)
        )
        let url = try metricsURL(for: instanceID, phase: phase)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try encoder.encode(artifact).write(to: url, options: [.atomic])
            let verified = try JSONDecoder().decode(
                GuestLightweightMetricsArtifact.self,
                from: Data(contentsOf: url, options: [.mappedIfSafe])
            )
            guard verified == artifact else {
                throw GuestLightweightProfileError.metricsInvalid("atomic artifact verification did not match")
            }
        } catch let error as GuestLightweightProfileError {
            throw error
        } catch {
            throw GuestLightweightProfileError.metricsInvalid(error.localizedDescription)
        }
        return artifact
    }

    private func metricsURL(for instanceID: UUID, phase: GuestLightweightMetricsPhase) throws -> URL {
        let base = try prepareMetricsDirectory(for: instanceID)
        return base.appendingPathComponent("metrics-\(phase.rawValue).v1.json", isDirectory: false)
    }

    private func prepareMetricsDirectory(for instanceID: UUID) throws -> URL {
        let manager = FileManager.default
        let base = receiptDirectory.standardizedFileURL
        try manager.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = base.appendingPathComponent(instanceID.uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func captureMetricsFence(_ client: ADBClient, instanceID: UUID) async throws -> ADBSessionFenceSnapshot {
        let fence = await client.managedRootReadinessFenceSnapshot()
        guard let session = fence.fence else { throw GuestLightweightProfileError.sessionFenceMissing }
        guard session.instanceID == instanceID else {
            throw GuestLightweightProfileError.sessionFenceMismatch(
                expected: instanceID,
                actual: session.instanceID
            )
        }
        try await client.verifyManagedRootReadinessFence(fence)
        return fence
    }

    private static func metricValue(named name: String, in text: String) -> Int? {
        for line in text.split(whereSeparator: \.isNewline) {
            let value = String(line)
            guard value.hasPrefix("\(name):") else { continue }
            let tokens = value.split(whereSeparator: { !$0.isNumber })
            if let first = tokens.first, let number = Int(first) { return number }
        }
        return nil
    }

    private static func totalPSS(in text: String) -> Int? {
        for line in text.split(whereSeparator: \.isNewline) {
            let value = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.uppercased().hasPrefix("TOTAL PSS:") else { continue }
            let tokens = value.split(whereSeparator: { !$0.isNumber })
            if let first = tokens.first, let number = Int(first) { return number }
        }
        return nil
    }

    private static func cpuSamples(from text: String) -> [GuestLightweightCPUSample] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let raw = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let percentEnd = raw.firstIndex(of: "%") else { return nil }
            let percentText = raw[..<percentEnd].split(whereSeparator: { !$0.isNumber && $0 != "." }).last
            let percent = percentText.flatMap { Double($0) }
            let afterPercent = raw[raw.index(after: percentEnd)...].trimmingCharacters(in: .whitespaces)
            let firstToken = afterPercent.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? "unknown"
            let pid: Int32? = {
                let digits = firstToken.prefix(while: { $0.isNumber })
                return digits.isEmpty ? nil : Int32(digits)
            }()
            let process = firstToken.split(separator: "/", maxSplits: 1).last.map(String.init) ?? firstToken
            return GuestLightweightCPUSample(process: process, percent: percent, pid: pid, raw: raw)
        }
    }
}
