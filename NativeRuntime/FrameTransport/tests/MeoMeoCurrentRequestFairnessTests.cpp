#include "meomeo_current_request_fairness.h"

#include <cassert>
#include <cstdint>

using gfxstream::host::gl::MeoMeoCurrentRequestFairness;

using Fairness = MeoMeoCurrentRequestFairness;
using Tick = Fairness::Tick;

static Fairness::RetryOwner Owner(uint64_t sessionNonce, uint64_t euid,
                                  int64_t pid, uint32_t pidversion,
                                  uint32_t auditTokenWord = 0) {
    Fairness::RetryOwner owner;
    owner.sessionNonce = sessionNonce;
    owner.peerEuid = euid;
    owner.peerPid = pid;
    owner.peerPidversion = pidversion;
    owner.peerAuditToken[0] = auditTokenWord;
    return owner;
}

static void test_current_can_preempt_once_then_normal_retry_wins() {
    Fairness fairness;
    const auto owner = Owner(1, 501, 10, 7);

    assert(fairness.reserve(false, false, false, 0) == Fairness::Decision::Accept);
    assert(fairness.reserve(true, true, false, 1) == Fairness::Decision::PreemptNormal);
    // The producer releases the superseded normal slot and restores the
    // marker after that releaseSlotLocked() clears normal-completion state.
    fairness.normalPreempted();

    assert(fairness.reserve(true, true, false, 2) == Fairness::Decision::Reject);
    assert(fairness.reserve(false, false, false, 3) == Fairness::Decision::Accept);
    fairness.normalAccepted(owner, 3);
    fairness.normalCompleted();
    assert(!fairness.currentPreemptedNormal());
}

static void test_retry_lease_has_a_finite_monotonic_deadline() {
    Fairness fairness;
    const auto owner = Owner(2, 501, 11, 8);
    const Tick lease = Fairness::kRetryLeaseNanoseconds;

    assert(fairness.normalNeedsRetry(owner, 0));
    assert(fairness.normalRetryPending(lease - 1));
    assert(fairness.reserve(true, false, false, lease - 1) ==
           Fairness::Decision::Reject);

    // The normal peer may keep returning NO_FRAME, but this does not extend
    // the original deadline.
    assert(!fairness.normalNeedsRetry(owner, lease - 1));
    assert(!fairness.normalNeedsRetry(owner, lease));
    assert(!fairness.normalRetryPending(lease));
    assert(fairness.reserve(true, false, false, lease) == Fairness::Decision::Accept);
    assert(fairness.retryLeaseOccupied());
}

static void test_normal_admission_consumes_its_lease() {
    Fairness fairness;
    const auto owner = Owner(3, 501, 12, 9);

    assert(fairness.normalNeedsRetry(owner, 0));
    assert(fairness.reserve(false, false, false, 1) == Fairness::Decision::Accept);
    fairness.normalAccepted(owner, 1);
    assert(!fairness.retryLeaseOccupied());
    assert(fairness.normalNeedsRetry(owner, 2));
}

static void test_dead_or_canceled_owner_can_clear_lease() {
    Fairness fairness;
    const auto owner = Owner(4, 501, 13, 10);
    const auto other = Owner(5, 501, 14, 11);
    const auto sameProcessDifferentAudit = Owner(4, 501, 13, 10, 1);

    assert(fairness.normalNeedsRetry(owner, 0));
    assert(!fairness.clearNormalRetry(other));
    // PID/euid/pidversion/session alone are insufficient: an audit-token
    // change must not let a different process identity consume the lease.
    assert(!fairness.clearNormalRetry(sameProcessDifferentAudit));
    assert(fairness.reserve(true, false, false, 1) == Fairness::Decision::Reject);
    assert(fairness.clearNormalRetry(owner));
    assert(fairness.reserve(true, false, false, 2) == Fairness::Decision::Accept);
}

static void test_full_ring_retry_cannot_become_an_infinite_barrier() {
    Fairness fairness;
    const auto owner = Owner(6, 501, 15, 12);

    // The capture worker calls normalNeedsRetry() after the policy accepts a
    // normal request but the slot scan finds a full ring.
    assert(fairness.reserve(false, false, false, 0) == Fairness::Decision::Accept);
    assert(fairness.normalNeedsRetry(owner, 1));

    assert(fairness.reserve(true, false, false, Fairness::kRetryLeaseNanoseconds) ==
           Fairness::Decision::Reject);
    // A non-retrying/full-ring normal client cannot extend the lease past its
    // original deadline, so current repaint eventually gets a turn.
    assert(fairness.reserve(true, false, false,
                            1 + Fairness::kRetryLeaseNanoseconds) ==
           Fairness::Decision::Accept);
}

static void test_current_requests_remain_serialized() {
    Fairness fairness;

    assert(fairness.reserve(true, false, false, 0) == Fairness::Decision::Accept);
    assert(fairness.reserve(true, true, true, 1) == Fairness::Decision::Reject);
}

int main() {
    test_current_can_preempt_once_then_normal_retry_wins();
    test_retry_lease_has_a_finite_monotonic_deadline();
    test_normal_admission_consumes_its_lease();
    test_dead_or_canceled_owner_can_clear_lease();
    test_full_ring_retry_cannot_become_an_infinite_barrier();
    test_current_requests_remain_serialized();
    return 0;
}
