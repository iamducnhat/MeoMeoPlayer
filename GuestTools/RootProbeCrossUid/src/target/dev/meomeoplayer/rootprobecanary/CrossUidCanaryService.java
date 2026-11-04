// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecanary;

import android.app.Service;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.Process;
import android.os.RemoteException;

import dev.meomeoplayer.rootprobecrossuid.CrossUidBinding;
import dev.meomeoplayer.rootprobecrossuid.CrossUidProtocol;

import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;

/**
 * The target side of the separate-UID owned canary gate.
 *
 * The service is exported only behind a signature permission. It additionally
 * binds every transaction to the exact requester package, UID, PID, run token,
 * and target-generated session token. It returns metadata and a digest only;
 * marker bytes never cross Binder.
 */
public final class CrossUidCanaryService extends Service {
    private static final int CANARY_BYTES = 32;
    private static final SecureRandom RANDOM = new SecureRandom();

    private final IBinder binder = new TargetBinder();
    private String processName = "unavailable";
    private byte[] marker;
    private String markerSHA256 = "unavailable";
    private long targetAddress;
    private boolean ready;
    private String activeRunId;
    private String activeSessionId;
    private int activeRequesterUid;
    private int activeRequesterPid;
    private String activeRequesterPackage;

    @Override
    public void onCreate() {
        super.onCreate();
        processName = android.app.Application.getProcessName();
        if (processName == null || processName.length() == 0) processName = "unavailable";
        try {
            marker = new byte[CANARY_BYTES];
            RANDOM.nextBytes(marker);
            boolean nonzero = false;
            for (byte value : marker) {
                if (value != 0) {
                    nonzero = true;
                    break;
                }
            }
            if (!nonzero) marker[0] = 1;
            markerSHA256 = sha256(marker);
            targetAddress = TargetCanary.initialize(marker);
            ready = targetAddress > 0
                    && TargetCanary.length() == CANARY_BYTES
                    && TargetCanary.intact();
        } catch (LinkageError | RuntimeException error) {
            ready = false;
            targetAddress = 0;
            markerSHA256 = "unavailable";
        }
    }

    @Override
    public IBinder onBind(Intent intent) {
        return binder;
    }

    @Override
    public boolean onUnbind(Intent intent) {
        releaseMarkerIfActive();
        return false;
    }

    @Override
    public void onDestroy() {
        releaseMarkerIfActive();
        try {
            TargetCanary.release();
        } catch (LinkageError ignored) {
            // An unavailable native library is already represented as not ready.
        }
        super.onDestroy();
    }

    private synchronized CrossUidProtocol.Snapshot open(
            String runId, String requesterPackage, int requesterPid) {
        int callerUid = Binder.getCallingUid();
        int callerPid = Binder.getCallingPid();
        verifyRequester(callerUid, callerPid, requesterPackage, requesterPid);
        if (!CrossUidBinding.isToken(runId)) {
            throw new IllegalArgumentException("invalid requester run token");
        }
        if (!ready || targetAddress <= 0 || markerSHA256.equals("unavailable")) {
            throw new IllegalStateException("target canary is not ready");
        }
        if (activeSessionId != null) {
            throw new IllegalStateException("target already has an active session");
        }
        activeRunId = runId;
        activeSessionId = CrossUidProtocol.freshToken(RANDOM);
        activeRequesterUid = callerUid;
        activeRequesterPid = callerPid;
        activeRequesterPackage = requesterPackage;
        return snapshot(callerUid, callerPid);
    }

    private synchronized CrossUidProtocol.Snapshot snapshot(String sessionId) {
        int callerUid = Binder.getCallingUid();
        int callerPid = Binder.getCallingPid();
        verifyActive(callerUid, callerPid, sessionId);
        return snapshot(callerUid, callerPid);
    }

    private synchronized void release(String sessionId) {
        int callerUid = Binder.getCallingUid();
        int callerPid = Binder.getCallingPid();
        verifyActive(callerUid, callerPid, sessionId);
        releaseMarkerIfActive();
    }

    private CrossUidProtocol.Snapshot snapshot(int binderCallerUid, int binderCallerPid) {
        return new CrossUidProtocol.Snapshot(
                CrossUidProtocol.PROTOCOL_VERSION,
                CrossUidProtocol.TARGET_PACKAGE,
                activeRequesterPackage,
                processName,
                activeRunId,
                activeSessionId,
                Process.myPid(),
                Process.myUid(),
                activeRequesterPid,
                activeRequesterUid,
                binderCallerPid,
                binderCallerUid,
                targetAddress,
                markerSHA256,
                ready && targetAddress > 0,
                ready && targetAddress > 0 && TargetCanary.intact());
    }

    private void verifyRequester(
            int callerUid, int callerPid, String requesterPackage, int requestedPid) {
        if (callerUid <= 0 || callerPid <= 0 || requestedPid != callerPid) {
            throw new SecurityException("requester Binder peer mismatch");
        }
        if (!CrossUidProtocol.REQUESTER_PACKAGE.equals(requesterPackage)) {
            throw new SecurityException("unexpected requester package");
        }
        String[] packages = getPackageManager().getPackagesForUid(callerUid);
        boolean packageMatches = false;
        if (packages != null) {
            for (String packageName : packages) {
                if (requesterPackage.equals(packageName)) {
                    packageMatches = true;
                    break;
                }
            }
        }
        if (!packageMatches) throw new SecurityException("requester UID/package mismatch");
        if (callerUid == Process.myUid()) {
            throw new SecurityException("target and requester UIDs must differ");
        }
    }

    private void verifyActive(int callerUid, int callerPid, String sessionId) {
        if (activeSessionId == null
                || !activeSessionId.equals(sessionId)
                || callerUid != activeRequesterUid
                || callerPid != activeRequesterPid) {
            throw new SecurityException("cross-UID session or Binder peer mismatch");
        }
    }

    private synchronized void releaseMarkerIfActive() {
        if (activeSessionId != null) {
            try {
                TargetCanary.release();
            } catch (LinkageError ignored) {
                // Keep cleanup status bounded even if the library vanished.
            }
            activeRunId = null;
            activeSessionId = null;
            activeRequesterUid = 0;
            activeRequesterPid = 0;
            activeRequesterPackage = null;
            ready = false;
            targetAddress = 0;
            markerSHA256 = "unavailable";
            if (marker != null) Arrays.fill(marker, (byte) 0);
            marker = null;
        }
    }

    private final class TargetBinder extends Binder {
        @Override
        protected boolean onTransact(int code, Parcel data, Parcel reply, int flags)
                throws RemoteException {
            if (code == INTERFACE_TRANSACTION) {
                reply.writeString(CrossUidProtocol.DESCRIPTOR);
                return true;
            }
            data.enforceInterface(CrossUidProtocol.DESCRIPTOR);
            if (code == CrossUidProtocol.TRANSACTION_OPEN) {
                CrossUidProtocol.Snapshot value = open(
                        data.readString(), data.readString(), data.readInt());
                reply.writeNoException();
                value.writeToParcel(reply);
                return true;
            }
            if (code == CrossUidProtocol.TRANSACTION_SNAPSHOT) {
                CrossUidProtocol.Snapshot value = snapshot(data.readString());
                reply.writeNoException();
                value.writeToParcel(reply);
                return true;
            }
            if (code == CrossUidProtocol.TRANSACTION_RELEASE) {
                release(data.readString());
                reply.writeNoException();
                return true;
            }
            return super.onTransact(code, data, reply, flags);
        }
    }

    private static String sha256(byte[] value) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(value);
            StringBuilder output = new StringBuilder(digest.length * 2);
            for (byte item : digest) output.append(String.format("%02x", item & 0xff));
            return output.toString();
        } catch (Exception error) {
            throw new IllegalStateException("SHA-256 is unavailable", error);
        }
    }
}
