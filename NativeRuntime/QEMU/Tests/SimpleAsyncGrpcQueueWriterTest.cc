// Copyright (C) 2026 MeoMeoPlayer contributors
//
// Bounded regression for the queue-writer teardown contract in
// SimpleAsyncGrpc.h.  The production reactor uses the same queue state
// machine; this fake writer keeps the test independent of a live netsim
// endpoint while exercising the failed-write and close paths.

#include <cassert>
#include <condition_variable>
#include <mutex>
#include <thread>

#include "android/grpc/utils/SimpleAsyncGrpc.h"

namespace {

template <typename Message>
struct FakeWriter {
    virtual ~FakeWriter() = default;
    virtual void OnWriteDone(bool) {}

    void StartWrite(const Message* value) {
        ++start_count;
        last_value = *value;
    }

    int start_count = 0;
    int last_value = 0;
};

using QueueWriter = WithSimpleQueueWriter<FakeWriter<int>>;

template <typename Message>
struct BlockingFakeWriter {
    virtual ~BlockingFakeWriter() = default;
    virtual void OnWriteDone(bool) {}

    void StartWrite(const Message* value) {
        std::unique_lock<std::mutex> lock(mutex);
        startEntered = true;
        condition.notify_all();
        condition.wait(lock, [this] { return releaseStart; });
        lock.unlock();
        ++startCount;
        lastValue = *value;
    }

    void waitForStart() {
        std::unique_lock<std::mutex> lock(mutex);
        condition.wait(lock, [this] { return startEntered; });
    }

    void release() {
        {
            const std::lock_guard<std::mutex> lock(mutex);
            releaseStart = true;
        }
        condition.notify_all();
    }

    int startCount = 0;
    int lastValue = 0;

private:
    std::mutex mutex;
    std::condition_variable condition;
    bool startEntered = false;
    bool releaseStart = false;
};

using BlockingQueueWriter = WithSimpleQueueWriter<BlockingFakeWriter<int>>;

void failed_write_closes_queue() {
    QueueWriter writer;
    writer.Write(1);
    writer.Write(2);
    assert(writer.start_count == 1);
    assert(writer.last_value == 1);

    writer.OnWriteDone(false);
    assert(writer.start_count == 1);

    // A failed callback must reject a late external Write.  Starting it would
    // use the callback reactor after its call has entered teardown.
    writer.Write(3);
    assert(writer.start_count == 1);
}

void successful_write_drains_one_item() {
    QueueWriter writer;
    writer.Write(10);
    writer.Write(20);
    assert(writer.start_count == 1);

    writer.OnWriteDone(true);
    assert(writer.start_count == 2);
    assert(writer.last_value == 20);

    writer.OnWriteDone(true);
    assert(writer.start_count == 2);
}

void close_preserves_in_flight_item() {
    QueueWriter writer;
    writer.Write(100);
    writer.Write(200);
    writer.CloseWrites();
    writer.OnWriteDone(true);

    // The in-flight item is released by its completion callback.  The queued
    // item must not start after CloseWrites.
    assert(writer.start_count == 1);
    writer.Write(300);
    assert(writer.start_count == 1);
}

void close_interleaves_with_start_write() {
    BlockingQueueWriter writer;
    std::thread firstWrite([&writer] { writer.Write(1); });
    writer.waitForStart();

    // CloseWrites must wait for the in-flight StartWrite call rather than
    // racing its queue state.  Once the call returns, the completion callback
    // releases only that in-flight item and never starts a queued tail.
    std::thread close([&writer] { writer.CloseWrites(); });
    writer.release();
    firstWrite.join();
    close.join();

    writer.Write(2);
    writer.OnWriteDone(true);
    assert(writer.startCount == 1);
}

}  // namespace

int main() {
    failed_write_closes_queue();
    successful_write_drains_one_item();
    close_preserves_in_flight_item();
    close_interleaves_with_start_write();
    return 0;
}
