// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobecrossuid;

import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.RemoteException;

import java.security.SecureRandom;

/** Shared, narrow Binder protocol between the two owned QA APKs. */
public final class CrossUidProtocol {
    public static final String TARGET_PACKAGE = "dev.meomeoplayer.rootprobecanary";
    public static final String REQUESTER_PACKAGE = "dev.meomeoplayer.rootprobe.crossuid";
    public static final String TARGET_SERVICE =
            TARGET_PACKAGE + ".CrossUidCanaryService";
    public static final String BIND_PERMISSION =
            TARGET_PACKAGE + ".permission.BIND_CROSS_UID_CANARY";
    public static final String DESCRIPTOR =
            "dev.meomeoplayer.rootprobecrossuid.ICrossUidCanary";
    public static final int PROTOCOL_VERSION = 1;
    public static final int TRANSACTION_OPEN = IBinder.FIRST_CALL_TRANSACTION;
    public static final int TRANSACTION_SNAPSHOT = IBinder.FIRST_CALL_TRANSACTION + 1;
    public static final int TRANSACTION_RELEASE = IBinder.FIRST_CALL_TRANSACTION + 2;

    private CrossUidProtocol() {}

    public static String freshToken(SecureRandom random) {
        if (random == null) throw new IllegalArgumentException("missing secure random");
        byte[] bytes = new byte[16];
        random.nextBytes(bytes);
        StringBuilder output = new StringBuilder(bytes.length * 2);
        for (byte value : bytes) output.append(String.format("%02x", value & 0xff));
        return output.toString();
    }

    /** Metadata only; marker bytes never cross Binder or enter the evidence log. */
    public static final class Snapshot {
        public final int protocolVersion;
        public final String targetPackage;
        public final String requesterPackage;
        public final String targetProcess;
        public final String runId;
        public final String sessionId;
        public final int targetPid;
        public final int targetUid;
        public final int requesterPid;
        public final int requesterUid;
        public final int binderCallerPid;
        public final int binderCallerUid;
        public final long targetAddress;
        public final String markerSHA256;
        public final boolean ready;
        public final boolean intact;

        public Snapshot(
                int protocolVersion,
                String targetPackage,
                String requesterPackage,
                String targetProcess,
                String runId,
                String sessionId,
                int targetPid,
                int targetUid,
                int requesterPid,
                int requesterUid,
                int binderCallerPid,
                int binderCallerUid,
                long targetAddress,
                String markerSHA256,
                boolean ready,
                boolean intact) {
            this.protocolVersion = protocolVersion;
            this.targetPackage = targetPackage == null ? "unavailable" : targetPackage;
            this.requesterPackage = requesterPackage == null ? "unavailable" : requesterPackage;
            this.targetProcess = targetProcess == null ? "unavailable" : targetProcess;
            this.runId = runId == null ? "unavailable" : runId;
            this.sessionId = sessionId == null ? "unavailable" : sessionId;
            this.targetPid = targetPid;
            this.targetUid = targetUid;
            this.requesterPid = requesterPid;
            this.requesterUid = requesterUid;
            this.binderCallerPid = binderCallerPid;
            this.binderCallerUid = binderCallerUid;
            this.targetAddress = targetAddress;
            this.markerSHA256 = markerSHA256 == null ? "unavailable" : markerSHA256;
            this.ready = ready;
            this.intact = intact;
        }

        public void writeToParcel(Parcel parcel) {
            parcel.writeInt(protocolVersion);
            parcel.writeString(targetPackage);
            parcel.writeString(requesterPackage);
            parcel.writeString(targetProcess);
            parcel.writeString(runId);
            parcel.writeString(sessionId);
            parcel.writeInt(targetPid);
            parcel.writeInt(targetUid);
            parcel.writeInt(requesterPid);
            parcel.writeInt(requesterUid);
            parcel.writeInt(binderCallerPid);
            parcel.writeInt(binderCallerUid);
            parcel.writeLong(targetAddress);
            parcel.writeString(markerSHA256);
            parcel.writeInt(ready ? 1 : 0);
            parcel.writeInt(intact ? 1 : 0);
        }

        public static Snapshot readFromParcel(Parcel parcel) {
            return new Snapshot(
                    parcel.readInt(),
                    parcel.readString(),
                    parcel.readString(),
                    parcel.readString(),
                    parcel.readString(),
                    parcel.readString(),
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readLong(),
                    parcel.readString(),
                    parcel.readInt() != 0,
                    parcel.readInt() != 0);
        }
    }

    public interface Endpoint {
        Snapshot open(String runId, String requesterPackage, int requesterPid)
                throws RemoteException;

        Snapshot snapshot(String sessionId) throws RemoteException;

        void release(String sessionId) throws RemoteException;
    }

    public static Endpoint endpoint(IBinder remote) throws RemoteException {
        if (remote == null) throw new RemoteException("missing cross-UID target binder");
        if (!DESCRIPTOR.equals(remote.getInterfaceDescriptor())) {
            throw new RemoteException("unexpected cross-UID target binder descriptor");
        }
        return new Proxy(remote);
    }

    private static final class Proxy implements Endpoint {
        private final IBinder remote;

        Proxy(IBinder remote) {
            this.remote = remote;
        }

        @Override
        public Snapshot open(String runId, String requesterPackage, int requesterPid)
                throws RemoteException {
            Parcel data = Parcel.obtain();
            Parcel reply = Parcel.obtain();
            try {
                data.writeInterfaceToken(DESCRIPTOR);
                data.writeString(runId);
                data.writeString(requesterPackage);
                data.writeInt(requesterPid);
                transact(TRANSACTION_OPEN, data, reply);
                return Snapshot.readFromParcel(reply);
            } finally {
                data.recycle();
                reply.recycle();
            }
        }

        @Override
        public Snapshot snapshot(String sessionId) throws RemoteException {
            Parcel data = Parcel.obtain();
            Parcel reply = Parcel.obtain();
            try {
                data.writeInterfaceToken(DESCRIPTOR);
                data.writeString(sessionId);
                transact(TRANSACTION_SNAPSHOT, data, reply);
                return Snapshot.readFromParcel(reply);
            } finally {
                data.recycle();
                reply.recycle();
            }
        }

        @Override
        public void release(String sessionId) throws RemoteException {
            Parcel data = Parcel.obtain();
            Parcel reply = Parcel.obtain();
            try {
                data.writeInterfaceToken(DESCRIPTOR);
                data.writeString(sessionId);
                transact(TRANSACTION_RELEASE, data, reply);
            } finally {
                data.recycle();
                reply.recycle();
            }
        }

        private void transact(int code, Parcel data, Parcel reply) throws RemoteException {
            if (!remote.transact(code, data, reply, 0)) {
                throw new RemoteException("cross-UID target transact returned false");
            }
            reply.readException();
        }
    }
}
