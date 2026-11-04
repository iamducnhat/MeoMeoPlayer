// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.rootprobe;

import android.app.Service;
import android.content.Intent;
import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.Process;
import android.os.RemoteException;

import java.security.MessageDigest;
import java.security.SecureRandom;

/**
 * Private target process for the opt-in same-UID cross-process QA diagnostic.
 *
 * The service is bound only by MainActivity and lives in the manifest's
 * :root_target process. It keeps one fresh, read-only 32-byte marker alive
 * until the controller unbinds. No marker bytes are returned to the
 * controller; only a SHA-256 digest and bounded metadata cross the Binder.
 */
public final class CompanionCanaryService extends Service {
    static final int CANARY_BYTES = 32;
    static final String PROCESS_NAME = "dev.meomeoplayer.rootprobe:root_target";
    static final String DESCRIPTOR =
            "dev.meomeoplayer.rootprobe.CompanionCanaryService";

    private final IBinder binder = new LocalBinder();
    private int targetPID;
    private int targetUID;
    private long targetAddress;
    private String markerSHA256;
    private String processName;
    private boolean ready;

    @Override
    public void onCreate() {
        super.onCreate();
        targetPID = Process.myPid();
        targetUID = Process.myUid();
        processName = android.app.Application.getProcessName();
        if (processName == null || processName.isEmpty()) {
            processName = "unavailable";
        }
        try {
            byte[] marker = new byte[CANARY_BYTES];
            new SecureRandom().nextBytes(marker);
            // Keep the test bounded even if an unusual provider returns an
            // all-zero marker; the marker remains fresh and random otherwise.
            boolean nonzero = false;
            for (byte value : marker) {
                if (value != 0) {
                    nonzero = true;
                    break;
                }
            }
            if (!nonzero) marker[0] = 1;
            markerSHA256 = sha256(marker);
            targetAddress = CompanionCanary.initialize(marker);
            ready = targetAddress > 0
                    && CompanionCanary.length() == CANARY_BYTES
                    && CompanionCanary.intact();
        } catch (LinkageError | RuntimeException error) {
            ready = false;
            targetAddress = 0;
            markerSHA256 = "unavailable";
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_NOT_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return binder;
    }

    @Override
    public void onDestroy() {
        try {
            CompanionCanary.release();
        } catch (LinkageError ignored) {
            // A failed native load is already represented as not ready.
        }
        ready = false;
        targetAddress = 0;
        super.onDestroy();
    }

    interface Endpoint {
        Snapshot snapshot() throws RemoteException;

        void releaseMarker() throws RemoteException;
    }

    static Endpoint endpoint(IBinder service) throws RemoteException {
        if (service instanceof LocalBinder) return (LocalBinder) service;
        return new Proxy(service);
    }

    final class LocalBinder extends Binder implements Endpoint {
        private static final int TRANSACTION_SNAPSHOT = FIRST_CALL_TRANSACTION;
        private static final int TRANSACTION_RELEASE = FIRST_CALL_TRANSACTION + 1;

        @Override
        public Snapshot snapshot() {
            return snapshot(Process.myUid());
        }

        private Snapshot snapshot(int binderCallerUID) {
            return new Snapshot(targetPID, targetUID, processName, binderCallerUID,
                    targetAddress, markerSHA256, ready, ready && CompanionCanary.intact());
        }

        @Override
        public void releaseMarker() {
            CompanionCanary.release();
            ready = false;
            targetAddress = 0;
            markerSHA256 = "unavailable";
        }

        @Override
        protected boolean onTransact(int code, Parcel data, Parcel reply, int flags)
                throws RemoteException {
            if (code == INTERFACE_TRANSACTION) {
                reply.writeString(DESCRIPTOR);
                return true;
            }
            data.enforceInterface(DESCRIPTOR);
            if (Binder.getCallingUid() != targetUID) {
                throw new SecurityException("companion binder caller UID is not target UID");
            }
            if (code == TRANSACTION_SNAPSHOT) {
                Snapshot value = snapshot(Binder.getCallingUid());
                reply.writeNoException();
                value.writeToParcel(reply);
                return true;
            }
            if (code == TRANSACTION_RELEASE) {
                releaseMarker();
                reply.writeNoException();
                return true;
            }
            return super.onTransact(code, data, reply, flags);
        }
    }

    private static final class Proxy implements Endpoint {
        private final IBinder remote;

        Proxy(IBinder remote) {
            if (remote == null) throw new IllegalArgumentException("missing companion binder");
            this.remote = remote;
        }

        @Override
        public Snapshot snapshot() throws RemoteException {
            Parcel data = Parcel.obtain();
            Parcel reply = Parcel.obtain();
            try {
                data.writeInterfaceToken(DESCRIPTOR);
                if (!DESCRIPTOR.equals(remote.getInterfaceDescriptor())) {
                    throw new RemoteException("unexpected companion binder descriptor");
                }
                if (!remote.transact(LocalBinder.TRANSACTION_SNAPSHOT, data, reply, 0)) {
                    throw new RemoteException("companion snapshot transact returned false");
                }
                reply.readException();
                return Snapshot.readFromParcel(reply);
            } finally {
                data.recycle();
                reply.recycle();
            }
        }

        @Override
        public void releaseMarker() throws RemoteException {
            Parcel data = Parcel.obtain();
            Parcel reply = Parcel.obtain();
            try {
                data.writeInterfaceToken(DESCRIPTOR);
                if (!DESCRIPTOR.equals(remote.getInterfaceDescriptor())) {
                    throw new RemoteException("unexpected companion binder descriptor");
                }
                if (!remote.transact(LocalBinder.TRANSACTION_RELEASE, data, reply, 0)) {
                    throw new RemoteException("companion release transact returned false");
                }
                reply.readException();
            } finally {
                data.recycle();
                reply.recycle();
            }
        }
    }

    static final class Snapshot {
        final int pid;
        final int uid;
        final String processName;
        final int binderCallerUID;
        final long address;
        final String markerSHA256;
        final boolean ready;
        final boolean intact;

        Snapshot(int pid, int uid, String processName, int binderCallerUID,
                long address, String markerSHA256, boolean ready, boolean intact) {
            this.pid = pid;
            this.uid = uid;
            this.processName = processName == null ? "unavailable" : processName;
            this.binderCallerUID = binderCallerUID;
            this.address = address;
            this.markerSHA256 = markerSHA256 == null ? "unavailable" : markerSHA256;
            this.ready = ready;
            this.intact = intact;
        }

        void writeToParcel(Parcel parcel) {
            parcel.writeInt(pid);
            parcel.writeInt(uid);
            parcel.writeString(processName);
            parcel.writeInt(binderCallerUID);
            parcel.writeLong(address);
            parcel.writeString(markerSHA256);
            parcel.writeInt(ready ? 1 : 0);
            parcel.writeInt(intact ? 1 : 0);
        }

        static Snapshot readFromParcel(Parcel parcel) {
            return new Snapshot(
                    parcel.readInt(),
                    parcel.readInt(),
                    parcel.readString(),
                    parcel.readInt(),
                    parcel.readLong(),
                    parcel.readString(),
                    parcel.readInt() != 0,
                    parcel.readInt() != 0);
        }
    }

    private static String sha256(byte[] value) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(value);
            StringBuilder output = new StringBuilder(digest.length * 2);
            for (byte item : digest) {
                output.append(String.format("%02x", item & 0xff));
            }
            return output.toString();
        } catch (Exception error) {
            throw new IllegalStateException("SHA-256 is unavailable", error);
        }
    }
}
