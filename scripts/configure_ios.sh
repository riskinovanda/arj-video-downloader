#!/usr/bin/env bash
set -euo pipefail

BUNDLE_ID="${1:-com.arj.videodownloader}"
PLIST="ios/Runner/Info.plist"
PBXPROJ="ios/Runner.xcodeproj/project.pbxproj"
PODFILE="ios/Podfile"

echo "==> Configuring iOS app for Bundle ID: $BUNDLE_ID"

# 1. Update Bundle ID and minimum iOS deployment target in Xcode project
if [ -f "$PBXPROJ" ]; then
  sed -i '' "s/PRODUCT_BUNDLE_IDENTIFIER = com\.arj\.arjVideoDownloader;/PRODUCT_BUNDLE_IDENTIFIER = ${BUNDLE_ID};/g" "$PBXPROJ"
  sed -i '' "s/PRODUCT_BUNDLE_IDENTIFIER = com\.arj\.arjVideoDownloader\.RunnerTests;/PRODUCT_BUNDLE_IDENTIFIER = ${BUNDLE_ID}.RunnerTests;/g" "$PBXPROJ"
  sed -i '' "s/IPHONEOS_DEPLOYMENT_TARGET = [0-9.]*;/IPHONEOS_DEPLOYMENT_TARGET = 15.0;/g" "$PBXPROJ"
fi

# 2. Configure Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ARJ Video Downloader" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string ARJ Video Downloader" "$PLIST"

# Allow in-app browser to load both HTTP & HTTPS sites
/usr/libexec/PlistBuddy -c "Delete :NSAppTransportSecurity" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "$PLIST"

# Keep downloaded videos private inside the app (hidden from Apple Files)
/usr/libexec/PlistBuddy -c "Set :UIFileSharingEnabled false" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :UIFileSharingEnabled bool false" "$PLIST"

/usr/libexec/PlistBuddy -c "Set :LSSupportsOpeningDocumentsInPlace false" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :LSSupportsOpeningDocumentsInPlace bool false" "$PLIST"

# Photo Library permissions (used only if user manually exports a video copy to Photos)
/usr/libexec/PlistBuddy -c "Set :NSPhotoLibraryAddUsageDescription ARJ Video Downloader needs permission to export a copy of a downloaded video to your Photo Library." "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :NSPhotoLibraryAddUsageDescription string ARJ Video Downloader needs permission to export a copy of a downloaded video to your Photo Library." "$PLIST"

/usr/libexec/PlistBuddy -c "Set :NSPhotoLibraryUsageDescription ARJ Video Downloader needs Photo Library access to save exported videos into an album." "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :NSPhotoLibraryUsageDescription string ARJ Video Downloader needs Photo Library access to save exported videos into an album." "$PLIST"

# Camera & Microphone purpose strings (required by Apple ITMS-90683 for WebView / AVFoundation SDK references)
/usr/libexec/PlistBuddy -c "Set :NSCameraUsageDescription ARJ Video Downloader may allow websites you visit in the in-app browser to access the camera if you choose to upload photos or videos." "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :NSCameraUsageDescription string ARJ Video Downloader may allow websites you visit in the in-app browser to access the camera if you choose to upload photos or videos." "$PLIST"

/usr/libexec/PlistBuddy -c "Set :NSMicrophoneUsageDescription ARJ Video Downloader may allow websites you visit in the in-app browser to access the microphone if you choose to record audio or video." "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :NSMicrophoneUsageDescription string ARJ Video Downloader may allow websites you visit in the in-app browser to access the microphone if you choose to record audio or video." "$PLIST"

# Declare non-exempt encryption as false so TestFlight doesn't stall on export compliance
/usr/libexec/PlistBuddy -c "Set :ITSAppUsesNonExemptEncryption false" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :ITSAppUsesNonExemptEncryption bool false" "$PLIST"

# Enable official iOS Background Fetch mode for URLSession background downloads
/usr/libexec/PlistBuddy -c "Delete :UIBackgroundModes" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :UIBackgroundModes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :UIBackgroundModes:0 string fetch" "$PLIST"

# 3. Ensure minimum iOS 15.0 in Podfile (required by ffmpeg_kit_flutter_new_min & modern plugins)
if [ -f "$PODFILE" ]; then
  sed -i '' "s/# platform :ios, '[0-9.]*'/platform :ios, '15.0'/g" "$PODFILE"
  sed -i '' "s/platform :ios, '[0-9.]*'/platform :ios, '15.0'/g" "$PODFILE"
fi

echo "==> iOS configuration complete."
