# Included by foxirom.mk
PRODUCT_PACKAGES += \
    org.foxirom.common \
    org.foxirom.common-preloaded-classes

# The apps on /system need it, so it has to be there too
PRODUCT_ARTIFACT_PATH_REQUIREMENT_ALLOWED_LIST += \
    system/etc/org.foxirom.common-preloaded-classes \
    system/etc/permissions/org.foxirom.common.xml \
    system/framework/oat/%/org.foxirom.common.odex \
    system/framework/oat/%/org.foxirom.common.vdex \
    system/framework/org.foxirom.common.apk

# It isn't an app, so Android never compiles it on the device
PRODUCT_DEXPREOPT_SPEED_APPS += \
    org.foxirom.common

# The apps which use it, see docs/common-libraries.md. Names which a device doesn't have are ignored.
# Not in the list on purpose:
# - DocumentsUI, ManagedProvisioning, PackageInstaller: they change dimensions of the libraries, their dialogs
#   and pages would look different
# - Glimpse, Twelve, FoxiAppSource: they need other versions of the libraries
# - ContactsProvider, HTMLViewer, MmsService, PrintSpooler, SettingsProvider, Shell and others which hardly use
#   the libraries, some of them run in system_server
$(call soong_config_set,shared_library_apk,name,org.foxirom.common)
$(call soong_config_set,shared_library_apk,apps, \
    AccessibilityMenu \
    Aperture \
    AudioFX \
    AvatarPicker \
    BuiltInPrintService \
    Camelot \
    Canvas \
    CaptivePortalLogin \
    CellBroadcastLegacyApp \
    CompanionDeviceManager \
    Contacts \
    ContactsPicker \
    CredentialManager \
    DeskClock \
    DeviceAsWebcam \
    DeviceDiagnostics \
    Dialer \
    EasterEgg \
    EmergencyInfo \
    Etar \
    ExactCalculator \
    EyeDropper \
    ImsServiceEntitlement \
    IntentResolver \
    Jelly \
    KeyChain \
    LatinIME \
    Launcher3QuickStep \
    LineageParts \
    LineageSetupWizard \
    LiveWallpapersPicker \
    MtpService \
    PrivateSpace \
    QuickAccessWallet \
    Recorder \
    Seedvault \
    Settings \
    SettingsIntelligence \
    SoundPicker \
    StatementService \
    Stk \
    StorageManager \
    SystemUI \
    Tag \
    TeleService \
    ThemePicker \
    Updater \
    messaging \
)

# Resources which an app and the libraries both have. They have the same value, or the app only needs its own one.
$(call soong_config_set,shared_library_apk,resource_overrides, \
    color/bubble_drop_target_background_color \
    color/material_grey_100 \
    color/materialColorOnPrimary \
    color/materialColorPrimary \
    color/primary_text_default_material_dark \
    color/secondary_text_default_material_dark \
    color/themed_icon_background_color \
    color/themed_icon_color \
    dimen/profile_badge_size \
    dimen/setup_design_card_view_intrinsic_height \
    dimen/setup_design_card_view_intrinsic_width \
    drawable/bubble_drop_target_background \
    integer/cancel_button_image_alpha \
    string/accessibility_close_overlay_action \
    string/accessibility_close_overlay_box_description \
    string/close_sheet \
    string/selected \
    style/Widget.Support.CoordinatorLayout \
    Contacts:color/ripple_material_dark \
    Seedvault:style/SudDescription \
    Seedvault:style/SudHeaderTitle \
    messaging:color/ripple_material_light \
)

# Modules with a copy of the resources: Launcher3QuickStepLib merges the ones of all its libraries, and the old
# support libraries have the same ones as AndroidX.
$(call soong_config_set,shared_library_apk,skipped_resources, \
    Launcher3QuickStepLib \
    android-support-compat-nodeps \
    android-support-v7-recyclerview-nodeps \
)
