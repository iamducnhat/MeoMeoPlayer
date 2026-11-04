// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.root;

import android.app.Application;

/** Starts the consent watcher whenever the preinstalled manager process loads. */
public final class RootManagerApplication extends Application {
    @Override
    public void onCreate() {
        super.onCreate();
        RootConsentService.ensureStarted(this);
    }
}
