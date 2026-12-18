#!/bin/bash
# Gera build/ExtendMac.app (com o APK dentro). Uso: ./build.sh [--install]
set -euo pipefail
cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BT="$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)"
JAR="$SDK/platforms/android-36/android.jar"
export JAVA_HOME="${EXTENDMAC_JAVA_HOME:-$(/usr/libexec/java_home -v 21)}"
export PATH="$JAVA_HOME/bin:$PATH"
KEYS="$HOME/.android/debug.keystore"
rm -rf build; mkdir -p build/classes build/dex

echo "== APK"
"$BT/aapt2" compile --dir android/res -o build/res.zip
"$BT/aapt2" link -o build/base.apk -I "$JAR" --manifest android/AndroidManifest.xml build/res.zip
javac -encoding UTF-8 --release 17 -Xlint:-options -cp "$JAR" -d build/classes $(find android/src -name '*.java')
"$BT/d8" --release --min-api 30 --lib "$JAR" --output build/dex $(find build/classes -name '*.class')
(cd build/dex && zip -q ../base.apk classes.dex)
"$BT/zipalign" -f 4 build/base.apk build/aligned.apk
[ -f "$KEYS" ] || keytool -genkeypair -keystore "$KEYS" -storepass android -keypass android \
  -alias androiddebugkey -keyalg RSA -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
"$BT/apksigner" sign --ks "$KEYS" --ks-pass pass:android --out build/ExtendMac.apk build/aligned.apk

echo "== App do Mac"
A=build/ExtendMac.app/Contents
mkdir -p "$A/MacOS" "$A/Resources"
cp mac/Info.plist "$A/"; cp build/ExtendMac.apk mac/AppIcon.icns "$A/Resources/"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 -import-objc-header mac/VirtualDisplay.h \
  mac/*.swift -o "$A/MacOS/ExtendMac"
# Defina EXTENDMAC_SIGN_ID para uma assinatura estável: sem ela o macOS esquece a permissão de Gravação de Tela a cada build.
codesign --force --sign "${EXTENDMAC_SIGN_ID:--}" build/ExtendMac.app

if [ "${1:-}" = "--install" ]; then
  rm -rf /Applications/ExtendMac.app
  ditto build/ExtendMac.app /Applications/ExtendMac.app
  echo "Instalado em /Applications/ExtendMac.app"
fi
