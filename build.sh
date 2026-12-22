#!/bin/sh
# Builds "Flipper Wallpaper.app" next to this script: an app that carries a wallpaper extension.
# Needs only the Xcode command line tools. "build.sh install" then moves it to /Applications.
set -e
cd "$(dirname "$0")"
APP="build/Flipper Wallpaper.app"; A="$APP/Contents"; X="$A/Extensions/FlipperWallpaperExtension.appex"; ARCH=$(uname -m)
rm -rf "$APP"
mkdir -p "$A/MacOS" "$A/Resources" "$X/Contents/MacOS" "$X/Contents/Resources"
cp Resources/* "$A/Resources/"; cp Resources/* Extension/LICENSE-Phosphene "$X/Contents/Resources/"
swiftc -Ounchecked -swift-version 5 -target "$ARCH-apple-macos26.0" Sources/Scene.swift Sources/main.swift -o "$A/MacOS/FlipperWallpaper" &
swiftc -Ounchecked -swift-version 5 -target "$ARCH-apple-macos26.0" -parse-as-library -module-name FlipperWallpaperExtension \
    -framework ExtensionFoundation -Xlinker -e -Xlinker _EXExtensionMain \
    -import-objc-header Extension/Protocol.h Sources/Scene.swift Extension/*.swift -o "$X/Contents/MacOS/FlipperWallpaperExtension"
wait $!
plist() {   # file, identifier, executable, type, extra keys
cat > "$1" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$2</string>
<key>CFBundleName</key><string>Flipper Wallpaper</string>
<key>CFBundleDisplayName</key><string>Flipper Wallpaper</string>
<key>CFBundleExecutable</key><string>$3</string>
<key>CFBundlePackageType</key><string>$4</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleShortVersionString</key><string>0.0.1</string>
<key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
<key>LSMinimumSystemVersion</key><string>26.0</string>
$5
</dict></plist>
P
}
plist "$A/Info.plist" local.flipper.wallpaper FlipperWallpaper APPL '<key>CFBundleIconFile</key><string>icon</string><key>LSUIElement</key><true/>'
plist "$X/Contents/Info.plist" local.flipper.wallpaper.extension FlipperWallpaperExtension 'XPC!' \
    '<key>EXAppExtensionAttributes</key><dict><key>EXExtensionPointIdentifier</key><string>com.apple.wallpaper</string></dict>'
codesign --force --sign - --entitlements Extension/sandbox.entitlements "$X"
codesign --force --sign - "$APP"
if [ "$1" = install ]; then
    # Moved, not copied: the system must know of one copy only.
    rm -rf "/Applications/Flipper Wallpaper.app"
    mv "$APP" /Applications/
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Flipper Wallpaper.app"
    echo "/Applications/Flipper Wallpaper.app"
else
    echo "$APP"
fi
