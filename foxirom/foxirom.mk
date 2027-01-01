# The apps of FoxiROM, included by vendor/lineage/config/common_mobile.mk.
# make-source.sh copies this folder to vendor/foxirom/apps.

# The libraries which the apps of the system share
$(call inherit-product, vendor/foxirom/apps/common/common.mk)

# Apps which use su without ACCESS_SUPERUSER in their manifest
$(call inherit-product, vendor/foxirom/apps/appfixes/appfixes.mk)

# Downloads optional apps, not there with DOWNLOAD_APPS=0
$(call inherit-product-if-exists, vendor/foxirom/apps/appsource/appsource.mk)

# Finds shortcuts for the search of the launcher
$(call inherit-product, vendor/foxirom/apps/search/search.mk)
