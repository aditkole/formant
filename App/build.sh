#!/bin/zsh
# Builds Formant.app, signs it with the Apple Development identity (so macOS keeps
# granted permissions across rebuilds), and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/Formant.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS
cp .build/release/Formant $APP/Contents/MacOS/
cp Info.plist $APP/Contents/
mkdir -p $APP/Contents/Resources && cp Resources/AppIcon.icns $APP/Contents/Resources/
IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" --identifier com.localdictation.app $APP
pkill -x Formant 2>/dev/null || true
rm -rf ~/Applications/Formant.app
mkdir -p ~/Applications && cp -R $APP ~/Applications/
echo "Installed ~/Applications/Formant.app (signed: ${IDENTITY:-ad hoc})"
[[ "$1" == "--run" ]] && open ~/Applications/Formant.app
true
