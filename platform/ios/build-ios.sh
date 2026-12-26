#!/bin/sh
set -eu

cd "$SRCROOT/../../../.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
# Use the same Vorbis decoder as the desktop backend. Verify the source before compilation.
decoder=platform/ios/build/stb_vorbis.c
digest=97a8febc738e6a29fafc8d8bc557c7f17ad3db7ba6544485f59395cc6008b764
if ! echo "$digest  $decoder" | shasum -a 256 -c - >/dev/null 2>&1; then
    mkdir -p platform/ios/build
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/nothings/stb/21866938dc8288aec83f31bb02e655a0d3847cd7/stb_vorbis.c" -o "$decoder.tmp"
    echo "$digest  $decoder.tmp" | shasum -a 256 -c -
    mv "$decoder.tmp" "$decoder"
fi
for tool in glslangValidator spirv-cross; do
    if ! command -v "$tool" >/dev/null; then
        echo "error: Missing $tool. Run brew install glslang spirv-cross" >&2
        exit 1
    fi
done
if [ -z "${JAVA_HOME:-}" ]; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
fi

sh ./gradlew :platform:ios:syncIosResources :platform:ios:compileMetalShaders \
    :platform:ios:embedAndSignAppleFrameworkForXcode

bundle="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
resources="$bundle/adoktl-resources"
# On case-insensitive volumes the old resource directory occupies the executable's path.
if [ -f "$bundle/adoktl/adoktl-resources.index" ] && [ ! -L "$bundle/adoktl" ] && [ ! -e "$resources" ]; then
    mv "$bundle/adoktl" "$resources"
fi
mkdir -p "$bundle/shaders"
rsync -a --delete platform/ios/build/bundle/adoktl/ "$resources/"
rsync -a --delete --include='*.metal' --exclude='*' platform/ios/build/metal/ "$bundle/shaders/"
