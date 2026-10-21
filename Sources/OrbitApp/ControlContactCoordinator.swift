import Foundation
import EmulatorCore

/// The per-instance contact table shared by the live display and macro
/// playback.  Android receives only physical IDs in 0...15; macro scripts
/// keep their own small logical namespace and are translated here before a
/// touch frame is sent.
@MainActor
public final class ControlContactCoordinator {
    private var allocator = ControlContactAllocator()
    private var profileOwners = Set<UUID>()

    func sync(profile: ControlProfile?) {
        for bindingID in profileOwners {
            allocator.release(owner: .mapping(bindingID))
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
        allocator.acquire(owner: .mapping(bindingID), preferredRange: preferredRange)
    }

    func releaseMapping(_ bindingID: UUID) {
        allocator.release(owner: .mapping(bindingID))
    }

    /// Macro IDs are intentionally restricted to the documented 0...15
    /// logical range.  They prefer the two macro slots, and may use a free
    /// mapping slot only when no profile has reserved it.  The allocator is
    /// the single source of truth, so a macro never reuses a live manual,
    /// pinch, mapping, or other macro contact.
    func acquireMacro(logicalID: Int) -> Int? {
        guard ControlContactID.physicalRange.contains(logicalID) else { return nil }
        return allocator.acquire(owner: .macro(logicalID))
    }

    func releaseMacro(logicalID: Int) {
        guard ControlContactID.physicalRange.contains(logicalID) else { return }
        allocator.release(owner: .macro(logicalID))
    }

    func reset() {
        allocator.reset()
        profileOwners.removeAll(keepingCapacity: true)
    }

    var allocations: [ControlContactOwner: Int] { allocator.owners }
}
