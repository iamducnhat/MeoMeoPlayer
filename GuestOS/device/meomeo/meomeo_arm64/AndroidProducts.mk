PRODUCT_MAKEFILES := \
    $(LOCAL_DIR)/meomeo_arm64.mk

# Keep this choice explicit for current AOSP lunch, where the release is a
# separate argument. `aosp_current` is the Android 16 release name at the
# pinned source tag used by Scripts/build-android-guest.sh.
COMMON_LUNCH_CHOICES := \
    meomeo_arm64-aosp_current-userdebug
