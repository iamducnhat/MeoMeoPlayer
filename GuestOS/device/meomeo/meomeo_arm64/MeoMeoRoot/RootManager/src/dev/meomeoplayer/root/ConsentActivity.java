// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.drawable.Drawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.content.res.Configuration;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Native Allow/Deny prompt for one waiting app UID. */
public final class ConsentActivity extends Activity {
    public static final String EXTRA_REQUEST_ID =
            "dev.meomeoplayer.root.extra.REQUEST_ID";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private AlertDialog dialog;
    private boolean decisionSubmitted;
    private boolean destroyed;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        int nightMode = getResources().getConfiguration().uiMode
                & Configuration.UI_MODE_NIGHT_MASK;
        setTheme(nightMode == Configuration.UI_MODE_NIGHT_YES
                ? android.R.style.Theme_Material_Dialog_Alert
                : android.R.style.Theme_Material_Light_Dialog_Alert);
        super.onCreate(savedInstanceState);
        RootConsentService.cancelRequestNotification(this);
        requestCurrentConsent();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        // The daemon exposes one pending slot. If the old caller disappeared
        // and a new caller replaced it, CLEAR_TOP can deliver the launch here
        // instead of constructing another Activity. Drop the old dialog and
        // re-query the authenticated slot; never reuse its UID or request ID.
        if (dialog != null) {
            dialog.dismiss();
            dialog = null;
        }
        decisionSubmitted = false;
        requestCurrentConsent();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        executor.shutdownNow();
        if (dialog != null && dialog.isShowing()) dialog.dismiss();
        super.onDestroy();
    }

    private void requestCurrentConsent() {
        executor.execute(new Runnable() {
            @Override
            public void run() {
                RootConsentProtocol.Pending pending = RootConsentProtocol.poll(ConsentActivity.this);
                Caller caller = pending == null ? null : resolveCaller(pending);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (destroyed) return;
                        if (pending == null || caller == null) {
                            finish();
                            return;
                        }
                        showDialog(pending, caller);
                    }
                });
            }
        });
    }

    private Caller resolveCaller(RootConsentProtocol.Pending pending) {
        PackageManager packageManager = getPackageManager();
        String[] packages;
        try {
            packages = packageManager.getPackagesForUid(pending.uid);
        } catch (RuntimeException error) {
            return null;
        }
        List<String> labels = new ArrayList<>();
        List<String> packageNames = new ArrayList<>();
        if (packages != null) {
            for (String packageName : packages) {
                if (packageName == null || packageName.isEmpty()) continue;
                packageNames.add(packageName);
                try {
                    ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
                    CharSequence label = info.loadLabel(packageManager);
                    labels.add(label == null || label.length() == 0
                            ? packageName : label.toString());
                } catch (PackageManager.NameNotFoundException ignored) {
                    labels.add(packageName);
                } catch (RuntimeException error) {
                    labels.add(packageName);
                }
            }
        }
        if (labels.isEmpty()) return null;
        Collections.sort(labels, String.CASE_INSENSITIVE_ORDER);
        Collections.sort(packageNames, String.CASE_INSENSITIVE_ORDER);
        StringBuilder labelText = new StringBuilder();
        for (String label : labels) {
            if (labelText.length() > 0) labelText.append(", ");
            labelText.append(label);
        }
        StringBuilder packageText = new StringBuilder();
        for (String packageName : packageNames) {
            if (packageText.length() > 0) packageText.append(", ");
            packageText.append(packageName);
        }
        Drawable icon = null;
        try {
            icon = packageManager.getApplicationIcon(packageNames.get(0));
        } catch (PackageManager.NameNotFoundException ignored) {
            // The package can disappear between the UID lookup and icon load.
        } catch (RuntimeException ignored) {
            // A package can disappear or become inaccessible while resolving.
        }
        return new Caller(labelText.toString(), packageText.toString(), icon);
    }

    private void showDialog(RootConsentProtocol.Pending pending, Caller caller) {
        if (dialog != null && dialog.isShowing()) return;
        decisionSubmitted = false;
        AlertDialog.Builder builder = new AlertDialog.Builder(this)
                .setTitle("Allow root access?")
                .setMessage(caller.label + " is requesting root access on this device.\n\n"
                        + caller.packageNames + "\nUID " + pending.uid)
                .setNegativeButton("Deny", null)
                .setNeutralButton("Allow once", null)
                .setPositiveButton("Always allow", null)
                .setOnCancelListener(new DialogInterface.OnCancelListener() {
                    @Override
                    public void onCancel(DialogInterface dialogInterface) {
                        submitDecision(pending, "deny");
                    }
                });
        if (caller.icon != null) builder.setIcon(caller.icon);
        dialog = builder.create();
        dialog.setCanceledOnTouchOutside(false);
        dialog.setOnShowListener(new DialogInterface.OnShowListener() {
            @Override
            public void onShow(DialogInterface ignored) {
                dialog.getButton(DialogInterface.BUTTON_NEGATIVE)
                        .setOnClickListener(new android.view.View.OnClickListener() {
                            @Override
                            public void onClick(android.view.View view) {
                                submitDecision(pending, "deny");
                            }
                        });
                dialog.getButton(DialogInterface.BUTTON_NEUTRAL)
                        .setOnClickListener(new android.view.View.OnClickListener() {
                            @Override
                            public void onClick(android.view.View view) {
                                submitDecision(pending, "allow-once");
                            }
                        });
                dialog.getButton(DialogInterface.BUTTON_POSITIVE)
                        .setOnClickListener(new android.view.View.OnClickListener() {
                            @Override
                            public void onClick(android.view.View view) {
                                submitDecision(pending, "allow-always");
                            }
                        });
            }
        });
        dialog.show();
    }

    private void submitDecision(RootConsentProtocol.Pending pending, String action) {
        if (decisionSubmitted) return;
        decisionSubmitted = true;
        if (dialog != null) {
            if (dialog.getButton(DialogInterface.BUTTON_NEGATIVE) != null) {
                dialog.getButton(DialogInterface.BUTTON_NEGATIVE).setEnabled(false);
            }
            if (dialog.getButton(DialogInterface.BUTTON_NEUTRAL) != null) {
                dialog.getButton(DialogInterface.BUTTON_NEUTRAL).setEnabled(false);
            }
            if (dialog.getButton(DialogInterface.BUTTON_POSITIVE) != null) {
                dialog.getButton(DialogInterface.BUTTON_POSITIVE).setEnabled(false);
            }
        }
        executor.execute(new Runnable() {
            @Override
            public void run() {
                boolean accepted = RootConsentProtocol.decide(ConsentActivity.this,
                        pending.requestId, action);
                mainHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (destroyed) return;
                        if (!accepted && !"deny".equals(action)) {
                            Toast.makeText(ConsentActivity.this,
                                    "The root request is no longer pending",
                                    Toast.LENGTH_SHORT).show();
                        }
                        if (dialog != null) dialog.dismiss();
                        finish();
                    }
                });
            }
        });
    }

    private static final class Caller {
        final String label;
        final String packageNames;
        final Drawable icon;

        Caller(String label, String packageNames, Drawable icon) {
            this.label = label;
            this.packageNames = packageNames;
            this.icon = icon;
        }
    }
}
