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
mkdir -p "$bundle/shaders"
rsync -a --delete platform/ios/build/bundle/adoktl/ "$bundle/adoktl/"
rsync -a --delete --include='*.metal' --exclude='*' platform/ios/build/metal/ "$bundle/shaders/"
