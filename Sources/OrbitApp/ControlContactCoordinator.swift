import Foundation
import EmulatorCore

/// The per-instance contact table shared by the live display and macro
/// playback. Android receives only physical IDs in 0...15; macro scripts use
/// the wider 0...1024 logical namespace and are translated here before a
/// touch frame is sent.
@MainActor
public final class ControlContactCoordinator {
    private var allocator = ControlContactAllocator()
    private var profileOwners = Set<UUID>()
    /// `allocator` keeps reservations for profile mappings so a future
    /// activation can retain its preferred ID. This set tracks contacts that
    /// are actually down right now; inactive mapping reservations therefore
    /// do not consume RuntimeBridge's ten-contact active limit.
    private var activeOwners = Set<ControlContactOwner>()
    private var externalActiveIDs = Set<Int>()

    public let maximumActiveContacts = ControlContactAllocator.defaultMaximumActiveContacts

    func sync(profile: ControlProfile?) {
        for bindingID in profileOwners {
            allocator.release(owner: .mapping(bindingID))
            activeOwners.remove(.mapping(bindingID))
        }
        profileOwners.removeAll(keepingCapacity: true)

        guard let profile else { return }
        for binding in profile.bindings where binding.isEnabled && binding.action.requiresMappingContact {
            let owner = ControlContactOwner.mapping(binding.id)
            let preferred = binding.contactID.map { $0...$0 }
            if allocator.acquire(owner: owner, preferredRange: preferred) != nil {
                profileOwners.insert(binding.id)
            }
        }
    }

    func acquireMapping(_ bindingID: UUID, preferredRange: ClosedRange<Int>? = nil) -> Int? {
        let owner = ControlContactOwner.mapping(bindingID)
        if activeOwners.contains(owner), let existing = allocator.id(for: owner) {
            return existing
        }
        guard activeContactCount < maximumActiveContacts else { return nil }
        guard let id = allocator.acquire(
            owner: owner,
            preferredRange: preferredRange,
            excluding: externalActiveIDs
        ) else { return nil }
        activeOwners.insert(owner)
        return id
    }

    func releaseMapping(_ bindingID: UUID) {
        let owner = ControlContactOwner.mapping(bindingID)
        activeOwners.remove(owner)
        allocator.release(owner: owner)
    }

    /// Translates a macro's logical 0...1024 ID to one stable physical slot.
    /// The allocator is the single source of truth, so a macro never reuses a
    /// live manual, pinch, mapping, or other macro contact. The active count
    /// is checked independently from profile reservations and is bounded by
    /// RuntimeBridge's ten simultaneous contacts.
    func acquireMacro(logicalID: Int) -> Int? {
        guard ControlContactID.macroLogicalRange.contains(logicalID) else { return nil }
        let owner = ControlContactOwner.macro(logicalID)
        if activeOwners.contains(owner), let existing = allocator.id(for: owner) {
            return existing
        }
        guard activeContactCount < maximumActiveContacts else { return nil }
        guard let id = allocator.acquire(owner: owner, excluding: externalActiveIDs) else { return nil }
        activeOwners.insert(owner)
        return id
    }

    func releaseMacro(logicalID: Int) {
        guard ControlContactID.macroLogicalRange.contains(logicalID) else { return }
        let owner = ControlContactOwner.macro(logicalID)
        activeOwners.remove(owner)
        allocator.release(owner: owner)
    }

    /// Keeps the shared active-contact budget aware of contacts owned by the
    /// deterministic planner. Planner IDs are already allocated by its
    /// value-type allocator; this set only prevents a macro from selecting an
    /// ID that is currently down in the display path.
    func updatePlannerActiveContacts(_ identifiers: Set<Int>) {
        externalActiveIDs = identifiers
    }

    /// AppKit-owned contacts (mouse and pinch) use fixed IDs. Marking them in
    /// the shared table makes the macro budget include a held mouse/pinch
    /// contact without moving those IDs into the macro allocator.
    @discardableResult
    func setManualContact(_ identifier: Int, active: Bool) -> Bool {
        setManualContacts([identifier], active: active)
    }

    /// Atomically admits or releases a group of AppKit-owned contacts. This
    /// is used by pinch, whose two fingers must either both enter the guest
    /// touch set or neither one may enter it. Reserving the first finger and
    /// then discovering that the second would exceed the backend limit would
    /// leave Android with a half-formed gesture.
    @discardableResult
    func setManualContacts(_ identifiers: [Int], active: Bool) -> Bool {
        guard !identifiers.isEmpty else { return true }
        let uniqueIdentifiers = Set(identifiers)
        guard uniqueIdentifiers.count == identifiers.count else { return false }
        let owners = identifiers.compactMap(manualOwner(for:))
        guard owners.count == identifiers.count else { return false }

        if active {
            let newOwners = owners.filter { !activeOwners.contains($0) }
            let currentIDs = activeContactIDs
            let additionalIDs = Set(newOwners.compactMap { allocator.id(for: $0) })
                .subtracting(currentIDs)
            guard activeContactCount + additionalIDs.count <= maximumActiveContacts else {
                return false
            }
            activeOwners.formUnion(newOwners)
        } else {
            activeOwners.subtract(owners)
        }
        return true
    }

    private func manualOwner(for identifier: Int) -> ControlContactOwner? {
        switch identifier {
        case ControlContactID.manualPrimary: return .manualPrimary
        case ControlContactID.manualSecondary: return .manualSecondary
        case ControlContactID.pinchFirst: return .pinchFirst
        case ControlContactID.pinchSecond: return .pinchSecond
        default: return nil
        }
    }

    func reset() {
        allocator.reset()
        profileOwners.removeAll(keepingCapacity: true)
        activeOwners.removeAll(keepingCapacity: true)
        externalActiveIDs.removeAll(keepingCapacity: true)
    }

    var allocations: [ControlContactOwner: Int] { allocator.owners }

    var activeContactCount: Int {
        activeContactIDs.count
    }

    private var activeContactIDs: Set<Int> {
        Set(activeOwners.compactMap { allocator.id(for: $0) })
            .union(externalActiveIDs)
    }
}
