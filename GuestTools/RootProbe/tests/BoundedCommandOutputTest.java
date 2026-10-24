// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.io.ByteArrayInputStream;
import java.io.PipedInputStream;
import java.io.PipedOutputStream;
import java.nio.charset.StandardCharsets;

/** JVM regression checks for inherited-pipe and output-bound behavior. */
public final class BoundedCommandOutputTest {
    private BoundedCommandOutputTest() {}

    public static void main(String[] args) throws Exception {
        BoundedCommandOutput.Result complete = BoundedCommandOutput.drain(
                new ByteArrayInputStream("0\nsmall".getBytes(StandardCharsets.US_ASCII)),
                500L, 1024);
        require(complete.complete(), "finite output was not fully drained");
        require(new String(complete.bytes, StandardCharsets.US_ASCII).equals("0\nsmall"),
                "finite output changed while draining");

        byte[] large = new byte[128];
        BoundedCommandOutput.Result truncated = BoundedCommandOutput.drain(
                new ByteArrayInputStream(large), 500L, 32);
        require(truncated.truncated, "output bound did not stop oversized output");
        require(!truncated.complete(), "truncated output was reported complete");
        require(truncated.bytes.length == 32, "bounded output size changed");

        PipedInputStream inheritedPipe = new PipedInputStream();
        PipedOutputStream inheritedWriter = new PipedOutputStream(inheritedPipe);
        long started = System.nanoTime();
        BoundedCommandOutput.Result heldOpen = BoundedCommandOutput.drain(
                inheritedPipe, 100L, 1024);
        long elapsedMs = (System.nanoTime() - started) / 1_000_000L;
        inheritedWriter.close();
        require(heldOpen.timedOut, "held-open inherited pipe did not hit drain deadline");
        require(!heldOpen.complete(), "held-open inherited pipe was reported complete");
        require(elapsedMs < 1000L, "held-open inherited pipe drain was unbounded");
        System.out.println("BoundedCommandOutputTest passed");
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
