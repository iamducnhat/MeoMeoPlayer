// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.performanceprobe;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.res.AssetFileDescriptor;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.Binder;
import android.os.CancellationSignal;
import android.os.ParcelFileDescriptor;
import android.os.Process;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Read-only bridge for the non-debuggable benchmark APK.
 *
 * The provider exposes only the current run's three result files. The runner
 * must first pass the capability URI, and every file URI is additionally
 * gated by the calling UID and by an in-process run-id allowlist. It never
 * accepts an arbitrary private path and has no mutating provider operations.
 */
public final class ResultProvider extends ContentProvider {
    public static final String AUTHORITY =
            "dev.meomeoplayer.performanceprobe.results";
    public static final String CAPABILITY_URI =
            "content://" + AUTHORITY + "/capability";
    private static final String FILES_SEGMENT = "files";
    private static final String CAPABILITY_SEGMENT = "capability";
    private static final String SCHEMA = "meomeoplayer.performance-probe-provider.v1";
    private static final Pattern RUN_ID = Pattern.compile(
            "[A-Za-z0-9][A-Za-z0-9_.-]{0,95}");
    private static final Pattern RESULT_NAME = Pattern.compile(
            "(results|samples)-([A-Za-z0-9][A-Za-z0-9_.-]{0,95})\\.(json|csv)");
    private static final Set<String> authorizedRuns = new HashSet<>();

    /** Authorize exactly one safe run id for this benchmark process. */
    public static void authorizeRun(String runId) {
        if (runId == null || !RUN_ID.matcher(runId).matches()) {
            throw new IllegalArgumentException("invalid performance-probe run id");
        }
        synchronized (authorizedRuns) {
            authorizedRuns.clear();
            authorizedRuns.add(runId);
        }
    }

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public String getType(Uri uri) {
        enforceCaller();
        if (isCapability(uri)) {
            return "vnd.android.cursor.item/vnd." + SCHEMA;
        }
        final File result;
        try {
            result = resolveAuthorizedResult(uri);
        } catch (FileNotFoundException error) {
            throw new IllegalArgumentException("result provider URI is not allowlisted", error);
        }
        if (result.getName().endsWith(".csv")) return "text/csv";
        return "application/json";
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection,
            String[] selectionArgs, String sortOrder) {
        enforceCaller();
        if (!isCapability(uri)) {
            throw new IllegalArgumentException("only the capability query is supported");
        }
        MatrixCursor cursor = new MatrixCursor(
                new String[] {"capable", "package", "uid", "schema"});
        cursor.addRow(new Object[] {
                1, getContext().getPackageName(), Binder.getCallingUid(), SCHEMA
        });
        return cursor;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode)
            throws FileNotFoundException {
        enforceCaller();
        if (!"r".equals(mode) && !"rt".equals(mode)) {
            throw new SecurityException("result provider is read-only");
        }
        File result = resolveAuthorizedResult(uri);
        return ParcelFileDescriptor.open(result,
                ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public AssetFileDescriptor openAssetFile(Uri uri, String mode,
            CancellationSignal signal) throws FileNotFoundException {
        ParcelFileDescriptor descriptor = openFile(uri, mode);
        return new AssetFileDescriptor(descriptor, 0,
                AssetFileDescriptor.UNKNOWN_LENGTH);
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException("result provider is read-only");
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException("result provider is read-only");
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection,
            String[] selectionArgs) {
        throw new UnsupportedOperationException("result provider is read-only");
    }

    private void enforceCaller() {
        int callingUid = Binder.getCallingUid();
        int ownUid = Process.myUid();
        if (callingUid != Process.SHELL_UID
                && callingUid != Process.ROOT_UID
                && callingUid != ownUid) {
            throw new SecurityException("result provider caller UID is not allowed");
        }
    }

    private static boolean isCapability(Uri uri) {
        if (uri == null || !AUTHORITY.equals(uri.getAuthority())) return false;
        List<String> segments = uri.getPathSegments();
        return segments.size() == 1 && CAPABILITY_SEGMENT.equals(segments.get(0))
                && uri.getQuery() == null;
    }

    private File resolveAuthorizedResult(Uri uri) throws FileNotFoundException {
        if (uri == null || !AUTHORITY.equals(uri.getAuthority())) {
            throw new FileNotFoundException("result provider authority mismatch");
        }
        List<String> segments = uri.getPathSegments();
        if (segments.size() != 2 || !FILES_SEGMENT.equals(segments.get(0))
                || uri.getQuery() != null) {
            throw new FileNotFoundException("result provider path is not an allowlisted file");
        }
        String filename = segments.get(1);
        Matcher matcher = RESULT_NAME.matcher(filename);
        if (!matcher.matches()) {
            throw new FileNotFoundException("result provider filename is not allowlisted");
        }
        String kind = matcher.group(1);
        String runId = matcher.group(2);
        String extension = matcher.group(3);
        if ("results".equals(kind) && !"json".equals(extension)) {
            throw new FileNotFoundException("result provider result extension mismatch");
        }
        synchronized (authorizedRuns) {
            if (!authorizedRuns.contains(runId)) {
                throw new FileNotFoundException("result provider run nonce is not authorized");
            }
        }
        File filesDir = getContext().getFilesDir();
        File candidate = new File(filesDir, filename);
        try {
            String filesRoot = filesDir.getCanonicalPath();
            String candidatePath = candidate.getCanonicalPath();
            if (!candidatePath.startsWith(filesRoot + File.separator)) {
                throw new FileNotFoundException("result provider path escaped files directory");
            }
        } catch (IOException error) {
            throw new FileNotFoundException("result provider path could not be resolved");
        }
        if (!candidate.isFile()) {
            throw new FileNotFoundException("result file is not available");
        }
        return candidate;
    }
}
