#!/usr/bin/env bash
set -euo pipefail

BUNDLE_ID="${1:-com.arj.videodownloader}"
PLIST="ios/Runner/Info.plist"
PBXPROJ="ios/Runner.xcodeproj/project.pbxproj"
PODFILE="ios/Podfile"

echo "==> Configuring iOS app for Bundle ID: $BUNDLE_ID"

# 1. Update Bundle ID for Runner target (keep RunnerTests distinct)
if [ -f "$PBXPROJ" ]; then
  sed -i '' "s/PRODUCT_BUNDLE_IDENTIFIER = com\.arj\.arjVideoDownloader;/PRODUCT_BUNDLE_IDENTIFIER = ${BUNDLE_ID};/g" "$PBXPROJ"
  sed -i '' "s/PRODUCT_BUNDLE_IDENTIFIER = com\.arj\.arjVideoDownloader\.RunnerTests;/PRODUCT_BUNDLE_IDENTIFIER = ${BUNDLE_ID}.RunnerTests;/g" "$PBXPROJ"
fi

# 2. Configure Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ARJ Video Downloader" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string ARJ Video Downloader" "$PLIST"

# Allow in-app browser to load both HTTP & HTTPS sites
/usr/libexec/PlistBuddy -c "Delete :NSAppTransportSecurity" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "$PLIST"

# Allow saving/sharing videos and accessing app folder in Apple Files
/usr/libexec/PlistBuddy -c "Set :UIFileSharingEnabled true" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :UIFileSharingEnabled bool true" "$PLIST"

/usr/libexec/PlistBuddy -c "Set :LSSupportsOpeningDocumentsInPlace true" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$PLIST"

/usr/libexec/PlistBuddy -c "Set :NSPhotoLibraryAddUsageDescription ARJ Video Downloader membutuhkan izin untuk menyimpan video yang diunduh ke Galeri." "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :NSPhotoLibraryAddUsageDescription string ARJ Video Downloader membutuhkan izin untuk menyimpan video yang diunduh ke Galeri." "$PLIST"

# Declare non-exempt encryption as false so TestFlight doesn't stall on export compliance
/usr/libexec/PlistBuddy -c "Set :ITSAppUsesNonExemptEncryption false" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :ITSAppUsesNonExemptEncryption bool false" "$PLIST"

# 3. Ensure minimum iOS 15.0 in Podfile
if [ -f "$PODFILE" ]; then
  sed -i '' "s/# platform :ios, '[0-9.]*'/platform :ios, '15.0'/g" "$PODFILE"
  sed -i '' "s/platform :ios, '[0-9.]*'/platform :ios, '15.0'/g" "$PODFILE"
fi

echo "==> iOS configuration complete."
