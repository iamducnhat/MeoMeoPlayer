// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

// This is the transition point for an approved root command. It is kept
// separate from /system/bin/su: su is the app-facing protocol client, while
// this binary is labelled with AOSP's public shell_exec entrypoint so it can
// transition into the userdebug `su` domain and immediately hand the command
// to the normal Android shell.

#include <errno.h>
#include <grp.h>
#include <signal.h>
#include <sys/prctl.h>
#include <unistd.h>

#include <cstdlib>
#include <cstring>

namespace {

constexpr int kUsageError = 64;
constexpr int kExecError = 127;

}  // namespace

int main(int argc, char** argv) {
    if (argc != 3 || strcmp(argv[1], "-c") != 0 || argv[2] == nullptr
            || argv[2][0] == '\0') {
        return kUsageError;
    }

    // If the broker connection worker disappears (for example because the
    // host closes the socket), terminate the command too. This prevents a
    // detached root shell from surviving a cancelled request.
    (void)prctl(PR_SET_PDEATHSIG, SIGKILL);

    (void)setgroups(0, nullptr);
    (void)setresgid(0, 0, 0);
    (void)setresuid(0, 0, 0);
    (void)setenv("PATH", "/system/bin:/system/xbin:/product/bin:/vendor/bin", 1);
    execl("/system/bin/sh", "sh", "-c", argv[2], static_cast<char*>(nullptr));
    return kExecError;
}
