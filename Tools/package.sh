#!/bin/zsh
# Builds a release PixelLab.app and wraps it in a drag-to-install DMG.
set -e
cd "$(dirname "$0")/.."
if [ -z "$DEVELOPER_DIR" ]; then
    if [ -d /Applications/Xcode.app/Contents/Developer ]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    else
        export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
    fi
fi
swift build -c release

# PUBLIC=1 Tools/package.sh builds a copy without the bundled API, for public release.
OUT=${PUBLIC:+dist-public}
OUT=${OUT:-dist}
APP=$OUT/PixelLab.app
rm -rf $OUT && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp .build/out/Products/Release/RawFlow $APP/Contents/MacOS/PixelLab
cp Packaging/Info.plist $APP/Contents/
ICON=$(mktemp -d)
xcrun actool Icon/RawFlow.icon --compile $ICON --platform macosx --minimum-deployment-target 26.0 \
    --app-icon RawFlow --output-partial-info-plist $ICON/partial.plist >/dev/null
cp $ICON/{Assets.car,RawFlow.icns} $APP/Contents/Resources/
cp Resources/agent-skill.md $APP/Contents/Resources/
cp -R Resources/*.lproj $APP/Contents/Resources/
[ -d Resources/lensfun ] && cp -R Resources/lensfun $APP/Contents/Resources/
[ -z "$PUBLIC" ] && [ -f Resources/agent.sealed ] && cp Resources/agent.sealed $APP/Contents/Resources/
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" $APP/Contents/Info.plist 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :NSHumanReadableCopyright string 'PixelLab'" $APP/Contents/Info.plist 2>/dev/null || true
strip -x $APP/Contents/MacOS/PixelLab
codesign --force --deep -s - $APP

STAGE=$OUT/dmg
mkdir -p $STAGE
cp -R $APP $STAGE/
ln -s /Applications $STAGE/Applications
# Icon of the mounted volume.
cp $ICON/RawFlow.icns $STAGE/.VolumeIcon.icns
hdiutil create -volname "PixelLab" -srcfolder $STAGE -ov -format UDZO -imagekey zlib-level=9 $OUT/PixelLab.dmg >/dev/null
rm -rf $STAGE
# Volume icon needs the "custom icon" Finder flag set inside the image.
MNT=$(mktemp -d)
hdiutil convert $OUT/PixelLab.dmg -format UDRW -o $OUT/rw.dmg >/dev/null
hdiutil attach $OUT/rw.dmg -nobrowse -mountpoint $MNT >/dev/null
SetFile -a C $MNT
hdiutil detach $MNT >/dev/null
rm $OUT/PixelLab.dmg
hdiutil convert $OUT/rw.dmg -format UDZO -imagekey zlib-level=9 -o $OUT/PixelLab.dmg >/dev/null
rm $OUT/rw.dmg
# Icon of the .dmg file itself in Finder.
swift Tools/seticon.swift $ICON/RawFlow.icns $OUT/PixelLab.dmg
du -sh $APP $OUT/PixelLab.dmg
