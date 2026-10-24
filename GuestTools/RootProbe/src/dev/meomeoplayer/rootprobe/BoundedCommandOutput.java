// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.Arrays;

/** Bounded, interruptible output drain for a process pipe that may be inherited. */
final class BoundedCommandOutput {
    private BoundedCommandOutput() {}

    static Result drain(InputStream input, long timeoutMs, int maxBytes) {
        if (input == null) throw new IllegalArgumentException("missing command output stream");
        if (timeoutMs <= 0) throw new IllegalArgumentException("output drain timeout must be positive");
        if (maxBytes <= 0) throw new IllegalArgumentException("output bound must be positive");

        ByteArrayOutputStream output = new ByteArrayOutputStream();
        DrainState state = new DrainState(input, output, maxBytes);
        Thread reader = new Thread(state, "rootprobe-command-output");
        reader.setDaemon(true);
        reader.start();

        boolean interrupted = false;
        try {
            reader.join(timeoutMs);
        } catch (InterruptedException error) {
            interrupted = true;
            Thread.currentThread().interrupt();
        }
        boolean timedOut = reader.isAlive();
        if (timedOut) {
            try {
                input.close();
            } catch (IOException ignored) {
                // The caller records stream cleanup separately.
            }
            reader.interrupt();
            try {
                reader.join(50L);
            } catch (InterruptedException error) {
                interrupted = true;
                Thread.currentThread().interrupt();
            }
        }
        return new Result(state.snapshot(), state.eof, state.truncated,
                timedOut, interrupted);
    }

    static final class Result {
        final byte[] bytes;
        final boolean eof;
        final boolean truncated;
        final boolean timedOut;
        final boolean interrupted;

        Result(byte[] bytes, boolean eof, boolean truncated, boolean timedOut,
                boolean interrupted) {
            this.bytes = bytes == null ? new byte[0] : Arrays.copyOf(bytes, bytes.length);
            this.eof = eof;
            this.truncated = truncated;
            this.timedOut = timedOut;
            this.interrupted = interrupted;
        }

        boolean complete() {
            return eof && !truncated && !timedOut && !interrupted;
        }
    }

    private static final class DrainState implements Runnable {
        private final InputStream input;
        private final ByteArrayOutputStream output;
        private final int maxBytes;
        volatile boolean eof;
        volatile boolean truncated;

        DrainState(InputStream input, ByteArrayOutputStream output, int maxBytes) {
            this.input = input;
            this.output = output;
            this.maxBytes = maxBytes;
        }

        @Override
        public void run() {
            byte[] buffer = new byte[4096];
            try {
                int count;
                while ((count = input.read(buffer)) >= 0) {
                    synchronized (output) {
                        int remaining = maxBytes - output.size();
                        if (remaining <= 0) {
                            truncated = true;
                            return;
                        }
                        int accepted = Math.min(count, remaining);
                        if (accepted > 0) output.write(buffer, 0, accepted);
                        if (accepted < count) {
                            truncated = true;
                            return;
                        }
                    }
                }
                eof = true;
            } catch (IOException ignored) {
                // An externally closed stream is a bounded drain failure, not EOF.
            }
        }

        byte[] snapshot() {
            synchronized (output) {
                return output.toByteArray();
            }
        }
    }
}
