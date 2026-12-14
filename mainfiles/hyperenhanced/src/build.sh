#!/bin/sh
# Rebuilds codec.dex from SetCodec.java.
# Needs a JDK (javac) and ONE of: dalvik-exchange (dx), d8, or the R8 jar (downloaded on demand).
# On Termux:  pkg install openjdk-17 curl   then   sh build.sh
set -e
cd "$(dirname "$0")"

R8_VERSION=${R8_VERSION:-8.5.35}
R8_JAR=${R8_JAR:-r8.jar}
R8_URL=https://maven.google.com/com/android/tools/r8/$R8_VERSION/r8-$R8_VERSION.jar

rm -rf classes out && mkdir classes
javac --release 8 -d classes SetCodec.java 2>&1 | grep -v 'warning' || true
[ -f classes/SetCodec.class ] || { echo "javac failed" >&2; exit 1; }

if command -v dalvik-exchange >/dev/null 2>&1; then
  dalvik-exchange --dex --output=codec.dex classes
elif command -v d8 >/dev/null 2>&1; then
  mkdir -p out && d8 --output out classes/*.class && mv out/classes.dex codec.dex
else
  if [ ! -f "$R8_JAR" ]; then
    echo "No dx/d8 found, downloading R8 $R8_VERSION ..."
    if command -v curl >/dev/null 2>&1; then
      curl -fL -o "$R8_JAR" "$R8_URL"
    elif command -v wget >/dev/null 2>&1; then
      wget -O "$R8_JAR" "$R8_URL"
    else
      echo "Need curl or wget to download $R8_URL" >&2; exit 1
    fi
  fi
  mkdir -p out
  java -cp "$R8_JAR" com.android.tools.r8.D8 --min-api 21 --no-desugaring --output out classes/*.class
  mv out/classes.dex codec.dex
fi
rm -rf classes out
echo "Built codec.dex - copy it over the one in the HyperEnhanced module (module root), or run pack.sh."
