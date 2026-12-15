#!/bin/zsh
# Builds Submix.app next to this script.
set -e
cd "$(dirname "$0")"
APP=Submix.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp Fonts/ChicagoFLF.ttf $APP/Contents/Resources/
swiftc -O -swift-version 5 -parse-as-library Sources/*.swift -o $APP/Contents/MacOS/Submix

# The virtual microphone driver rides inside the app. Submix installs it on request.
DRIVER=$APP/Contents/Resources/SubmixMic.driver
mkdir -p $DRIVER/Contents/MacOS
cp Driver/Info.plist $DRIVER/Contents/Info.plist
clang -bundle -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=14.2 -Wall -Werror=incompatible-pointer-types \
  -Wno-unused-parameter -framework CoreAudio -framework CoreFoundation Driver/SubmixMic.c \
  -o $DRIVER/Contents/MacOS/SubmixMic
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Submix</string>
  <key>CFBundleIdentifier</key><string>com.banqed.submix</string>
  <key>CFBundleExecutable</key><string>Submix</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.6.2</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>ATSApplicationFontsPath</key><string>.</string>
  <key>NSMicrophoneUsageDescription</key><string>Submix plays your microphone back to you as sidetone when you switch that on.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Submix reads the sound of the apps you add so it can mix them and play them to your chosen output.</string>
</dict></plist>
PLIST
# Sign with a stable local identity if one exists, so privacy grants
# (System Audio Recording) survive rebuilds. Ad-hoc signing ties them
# to the binary hash instead, so they silently stop working after each build.
IDENTITY="${SIGN_IDENTITY:-Tyler Local Code Signing}"
if security find-identity -p codesigning | grep -q "$IDENTITY"; then
  codesign --force --sign "$IDENTITY" $DRIVER
  codesign --force --sign "$IDENTITY" $APP
else
  echo "warning: '$IDENTITY' not found, ad-hoc signing (permissions reset each build)"
  codesign --force --sign - $DRIVER
  codesign --force --sign - $APP
fi
echo "Built $PWD/$APP"
