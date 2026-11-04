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

    /// Rebuilds profile reservations transactionally and returns the exact
    /// physical IDs that the value-type planner must use for this profile.
    ///
    /// A profile transition is deferred when every enabled mapping cannot be
    /// reserved alongside active macro/manual owners.  Keeping the old table
    /// in that case is important: assigning a partial table here would let a
    /// newly-created planner independently choose a different physical ID.
    @discardableResult
    func sync(profile: ControlProfile?) -> [UUID: Int]? {
        var candidateAllocator = allocator
        var candidateActiveOwners = activeOwners
        for bindingID in profileOwners {
            candidateAllocator.release(owner: .mapping(bindingID))
            candidateActiveOwners.remove(.mapping(bindingID))
        }

        var candidateProfileOwners = Set<UUID>()
        var assignments: [UUID: Int] = [:]
        if let profile {
            for binding in profile.bindings where binding.isEnabled && binding.action.requiresMappingContact {
                let owner = ControlContactOwner.mapping(binding.id)
                let physicalID: Int?
                if let preferredID = binding.contactID,
                   let preferred = candidateAllocator.acquire(
                       owner: owner,
                       preferredRange: preferredID...preferredID
                   ) {
                    physicalID = preferred
                } else {
                    // A persisted ID is a preference, not a permanent lease.
                    // A macro may currently occupy it, so retry the remaining
                    // editable mapping range before deferring the transition.
                    physicalID = candidateAllocator.acquire(
                        owner: owner,
                        preferredRange: ControlContactID.mappingRange
                    )
                }
                guard let physicalID else {
                    return nil
                }
                candidateProfileOwners.insert(binding.id)
                assignments[binding.id] = physicalID
            }
        }

        allocator = candidateAllocator
        activeOwners = candidateActiveOwners
        profileOwners = candidateProfileOwners
        return assignments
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

    /// Checks a complete planner candidate against contacts owned by this
    /// coordinator. `externalActiveIDs` is the previously committed planner
    /// set, so it is replaced by `identifiers` for this admission decision.
    /// A collision with a macro/manual/mapping owner is rejected even when the
    /// candidate's own frame has ten or fewer points.
    func canAdmitPlannerContacts(_ identifiers: Set<Int>) -> Bool {
        guard identifiers.isSubset(of: ControlContactID.physicalRange) else { return false }
        let ownedIDs = Set(activeOwners.compactMap { allocator.id(for: $0) })
        guard ownedIDs.isDisjoint(with: externalActiveIDs),
              ownedIDs.isDisjoint(with: identifiers) else {
            return false
        }
        return ownedIDs.union(identifiers).count <= maximumActiveContacts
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
            let requestedIDs = Set(owners.compactMap { allocator.id(for: $0) })
            // A planner pinch can use the same reserved physical range as
            // AppKit's mouse/pinch contacts. Reject the manual admission if
            // that ID is already down through the planner, even when it
            // would not increase the union's cardinality.
            guard requestedIDs.isDisjoint(with: externalActiveIDs) else { return false }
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
