// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.Arrays;

/** Bounded output drain used after the fixed root command exits. */
public final class BoundedCommandOutput {
    private BoundedCommandOutput() {}

    public static Result drain(InputStream input, long timeoutMs, int maxBytes) {
        if (input == null || timeoutMs <= 0 || maxBytes <= 0) {
            throw new IllegalArgumentException("invalid bounded output arguments");
        }
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        DrainState state = new DrainState(input, output, maxBytes);
        Thread reader = new Thread(state, "cross-uid-root-output");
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
                // Cleanup is represented in the result; the stream may already be closed.
            }
            reader.interrupt();
            try {
                reader.join(50L);
            } catch (InterruptedException error) {
                interrupted = true;
                Thread.currentThread().interrupt();
            }
        }
        return new Result(state.snapshot(), state.eof, state.truncated, timedOut, interrupted);
    }

    public static final class Result {
        public final byte[] bytes;
        public final boolean eof;
        public final boolean truncated;
        public final boolean timedOut;
        public final boolean interrupted;

        Result(byte[] bytes, boolean eof, boolean truncated, boolean timedOut,
                boolean interrupted) {
            this.bytes = bytes == null ? new byte[0] : Arrays.copyOf(bytes, bytes.length);
            this.eof = eof;
            this.truncated = truncated;
            this.timedOut = timedOut;
            this.interrupted = interrupted;
        }

        public boolean complete() {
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
            byte[] buffer = new byte[1024];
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
                // The caller treats an interrupted or closed drain as incomplete.
            }
        }

        byte[] snapshot() {
            synchronized (output) {
                return output.toByteArray();
            }
        }
    }
}
