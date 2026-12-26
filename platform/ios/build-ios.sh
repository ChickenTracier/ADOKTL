#!/bin/sh
set -eu

cd "$SRCROOT/../../../.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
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
