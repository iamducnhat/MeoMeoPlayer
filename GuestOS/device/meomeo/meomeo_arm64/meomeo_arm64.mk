# MeoMeoPlayer's small product overlay for the official AOSP goldfish ARM64
# guest. The board, kernel, HALs and emulator-facing device files remain owned
# by AOSP's device/generic/goldfish tree.
#
# This is intentionally one fixed userdebug product. It includes a real
# app-facing root service/client behind an in-guest consent switch. The root
# path and Play Store integration (when the required external signed bundle is
# supplied to the Linux build) live in this same booted guest; toggling root
# never chooses another AVD, image or profile.

MEOMEO_DEVICE_PATH := device/meomeo/meomeo_arm64
MEOMEO_LIGHTWEIGHT_PROFILE ?= gaming_4gb

# Goldfish derives its four read-only image formats from this knob. Declare
# the product policy explicitly; the builder also exports the knob before
# lunch and verifies final dumpvars rather than assuming a parse order. Keep
# the inherited fstab contract, 16 KiB EROFS pcluster and default compressor.
EMULATOR_RO_PARTITION_FS := erofs
BOARD_SYSTEMIMAGE_FILE_SYSTEM_TYPE := $(EMULATOR_RO_PARTITION_FS)
BOARD_SYSTEM_EXTIMAGE_FILE_SYSTEM_TYPE := $(EMULATOR_RO_PARTITION_FS)
BOARD_PRODUCTIMAGE_FILE_SYSTEM_TYPE := $(EMULATOR_RO_PARTITION_FS)
BOARD_VENDORIMAGE_FILE_SYSTEM_TYPE := $(EMULATOR_RO_PARTITION_FS)

# The macOS player window owns Back/Home/Recent as physical toolbar buttons.
# This overlay removes the duplicate Android software bar/taskbar while
# preserving the framework's normal input and IME behavior.
DEVICE_PACKAGE_OVERLAYS += \
    $(MEOMEO_DEVICE_PATH)/overlay

$(call inherit-product, device/generic/goldfish/64bitonly/product/sdk_phone64_arm64.mk)

# Keep userdebug, ADB, root broker and SELinux behavior while pinning release
# ART and dropping Java local-variable debug tables. The bound V27 baseline
# already has release ART, so that flag is a reproducibility guard, not a size
# win. JDWP retains stack traces but exposes less local-variable information.
PRODUCT_ART_TARGET_INCLUDE_DEBUG_BUILD := false
PRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true

# TeleService (the com.android.phone APK) is a persistent product core app:
# its SIM-state receiver and phone services are active during boot. Keep this
# AOT request scoped to the TeleService module. Do not change the product-wide
# compiler filter, ART/JIT properties, or boot timeout policy here.
PRODUCT_DEXPREOPT_SPEED_APPS += \
    TeleService

# The first matched EROFS build produced 983.8 MiB of AOSP-only logical
# partitions. A 1 GiB group leaves 40.2 MiB before the next candidate's
# DeviceDiagnostics and Traceur removals; verify the final lpmake layout in the
# build. The private GMS bundle has a separate 1.5 GiB budget. Give the full
# profile 2 GiB for its restored apps and future product additions. The
# canonical goldfish layout is super = dynamic group + 8 MiB metadata slack.
MEOMEO_DYNAMIC_PARTITIONS_MIB := 1024
ifneq ($(wildcard $(MEOMEO_DEVICE_PATH)/gms/Android.bp),)
MEOMEO_DYNAMIC_PARTITIONS_MIB := 1536
endif
ifeq ($(MEOMEO_LIGHTWEIGHT_PROFILE),full)
MEOMEO_DYNAMIC_PARTITIONS_MIB := 2048
endif
BOARD_EMULATOR_DYNAMIC_PARTITIONS_SIZE := $(shell expr $(MEOMEO_DYNAMIC_PARTITIONS_MIB) \* 1048576 )
BOARD_SUPER_PARTITION_SIZE := $(shell expr $(BOARD_EMULATOR_DYNAMIC_PARTITIONS_SIZE) + 8388608 )

# The goldfish product inherits the emu64a board details above. Keep
# PRODUCT_DEVICE=emu64a so AOSP resolves the official goldfish board and its
# kernel-ranchu/fstab inputs; PRODUCT_NAME is the MeoMeoPlayer product key.
PRODUCT_NAME := meomeo_arm64
PRODUCT_BRAND := MeoMeoPlayer
PRODUCT_MANUFACTURER := MeoMeoPlayer
PRODUCT_MODEL := MeoMeoPlayer ARM64 Developer Device

# MeoMeoHome, the native browser shell and the native root broker/client
# sources are staged by the build script from separately owned GuestTools
# directories. The RootManager manifest and Java UI stay in this product
# overlay with their SELinux app label. Root control is explicit and visible;
# it is not an Integrity or Play Store implementation.
PRODUCT_PACKAGES += \
    MeoMeoHome \
    MeoMeoBrowser \
    MeoMeoRoot \
    meomeorootd \
    MeoMeoSu \
    MeoMeoRootShell \
    MeoMeoRootCtl

# The platform-signed manager must receive root requests after boot even when
# its task is closed. These privileges permit the consent service/dialog;
# root grants remain authenticated decisions in meomeorootd.
PRODUCT_COPY_FILES += \
    $(MEOMEO_DEVICE_PATH)/permissions/privapp-permissions-meomeoplayer-root.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/privapp-permissions-meomeoplayer-root.xml

# MeoMeoHome is a product/privileged HOME app. Android 16 requires its
# signature|privileged WallpaperManager permission to be explicitly
# allowlisted in the same product partition as the APK.
PRODUCT_COPY_FILES += \
    $(MEOMEO_DEVICE_PATH)/permissions/privapp-permissions-meomeoplayer-home.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/privapp-permissions-meomeoplayer-home.xml

# AOSP Android 16 stops launcher-capable system packages during initial user
# creation unless they are listed in the initial non-stopped allowlist. Keep
# the root manager eligible for its direct-boot receiver on a fresh guest;
# Package Manager still preserves an explicit user force-stop afterwards.
PRODUCT_COPY_FILES += \
    $(MEOMEO_DEVICE_PATH)/sysconfig/initial-package-stopped-states-meomeo.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/initial-package-stopped-states-meomeo.xml

# The inherited goldfish product declares a relaxed artifact-path requirement
# for its system image. These product-owned system executables and init rc are
# intentional additions to that image, so keep the exception explicit and
# scoped to their exact output paths.
PRODUCT_ARTIFACT_PATH_REQUIREMENT_ALLOWED_LIST += \
    system/bin/meomeorootd \
    system/bin/meomeo-root-shell \
    system/bin/meomeo-rootctl \
    system/bin/su \
    system/etc/init/meomeorootd.rc

# Root is consent-off after first boot. MeoMeoRoot changes this property by
# talking to meomeorootd; no app can claim root by editing a local preference.
PRODUCT_SYSTEM_EXT_PROPERTIES += \
    persist.meomeo.root.enabled=0

# Goldfish normally advertises no hardware keys and forces a software
# navigation surface. The native player supplies those keys, so make the
# hardware-key contract explicit for PhoneWindowManager as well as the
# resource overlay above.
PRODUCT_DEFAULT_PROPERTY_OVERRIDES += \
    qemu.hw.mainkeys=1

# The policy is product-owned and is kept beside this fixed device overlay.
PRODUCT_PRIVATE_SEPOLICY_DIRS += \
    $(MEOMEO_DEVICE_PATH)/sepolicy/private

# The Linux build script creates this directory only after validating an
# operator-provided, signing-lineage-consistent Google bundle. No Google APK
# or key material is shipped in this repository.
ifneq ($(wildcard $(MEOMEO_DEVICE_PATH)/gms/Android.bp),)
# The validator emits this make fragment together with Android.bp. It carries
# the fixed, filtered Google XML allowlist (split permissions, sysconfig and
# the source privapp projections) into the matching product partitions. Keep
# the include required: a staged Android.bp without its generated copy-file
# contract is an incomplete GMS bundle and must fail the product parse.
include $(MEOMEO_DEVICE_PATH)/gms/gms-copy-files.mk

PRODUCT_PACKAGES += \
    MeoMeoPlayStore \
    MeoMeoGmsCore \
    MeoMeoGsf
PRODUCT_COPY_FILES += \
    $(MEOMEO_DEVICE_PATH)/gms/product-privapp-permissions.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/privapp-permissions-meomeoplayer-gms.xml \
    $(MEOMEO_DEVICE_PATH)/gms/system-ext-privapp-permissions.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/permissions/privapp-permissions-meomeoplayer-gsf.xml
endif

# Soong needs to scan the staged package namespace.
PRODUCT_SOONG_NAMESPACES += \
    $(MEOMEO_DEVICE_PATH)

# Keep the lightweight policy inside the built product so the Linux image
# provenance records exactly which optional user apps were considered. This is
# declarative data; it never removes an app from an already running userdata
# partition.
PRODUCT_COPY_FILES += \
    $(MEOMEO_DEVICE_PATH)/lightweight-policy.json:$(TARGET_COPY_OUT_PRODUCT)/etc/meomeo/lightweight-policy.json

# AOSP product inheritance is resolved through @inherit nodes after this
# makefile has been read. A direct filter-out here would therefore only filter
# this file's local words; it cannot reliably remove Calendar/Camera2/etc.
# inherited from core.mk. The selected, non-installable Soong override modules
# below participate in AOSP's final module-overrides pass instead. The broad
# lightweight list is gaming-only; the browser compatibility list is selected
# in every profile because the product browser owns the web role.
# MeoMeoBrowser owns the web role in every product profile.  Remove the
# inherited Browser2 module whenever that product app is shipped; this small
# compatibility group is independent of the broader gaming-only reduction.
PRODUCT_PACKAGES += MeoMeoBrowserLegacyOptionalAppOverrides
ifeq ($(MEOMEO_LIGHTWEIGHT_PROFILE),gaming_4gb)
PRODUCT_PACKAGES += MeoMeoLightweightOptionalAppOverrides
endif
