#!/bin/bash
set -euo pipefail

echo "=== 1. Configure Xcode (26/27+ SDK) ==="
ls -d /Applications/Xcode*.app 2>/dev/null || true
XCODE_APP=""
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  XCODE_APP="/Applications/Xcode.app"
else
  for pat in "/Applications/Xcode_27"*.app "/Applications/Xcode_26"*.app; do
    matches=( $pat )
    for m in "${matches[@]}"; do
      if [ -d "$m/Contents/Developer" ]; then
        XCODE_APP="$m"
      fi
    done
    [ -n "$XCODE_APP" ] && break
  done
fi
if [ -n "$XCODE_APP" ]; then
  echo "Using Xcode: $XCODE_APP"
  sudo xcode-select -s "$XCODE_APP/Contents/Developer"
fi
xcodebuild -version
sudo xcodebuild -runFirstLaunch || true
IOS_PLATFORM_READY=false
for attempt in 1 2 3 4 5; do
  echo "Ensuring iOS platform is installed (attempt $attempt)..."
  if sudo xcodebuild -downloadPlatform iOS; then
    echo "iOS platform ready."
    IOS_PLATFORM_READY=true
    break
  fi
  sleep 5
done
if [ "$IOS_PLATFORM_READY" = false ]; then
  echo "::error::Failed to install iOS platform via xcodebuild after 5 attempts." >&2
  exit 1
fi
if ! xcrun -sdk iphoneos metal --version >/dev/null 2>&1; then
  for attempt in 1 2 3; do
    echo "Downloading MetalToolchain (attempt $attempt)..."
    if sudo xcodebuild -downloadComponent MetalToolchain; then
      echo "MetalToolchain download succeeded."
      break
    fi
    sleep 5
  done
fi
xcrun --sdk iphoneos --show-sdk-version
xcrun -sdk iphoneos metal --version
xcodebuild -showsdks | grep -E "iOS [0-9]+" || {
  echo "::error::iOS SDK not recognized by xcodebuild." >&2
  exit 1
}

echo "=== 2. Install .NET 10 Runtime ==="
curl -sSL https://dot.net/v1/dotnet-install.sh | bash -s -- --channel 10.0 || true
if ! command -v dotnet > /dev/null || ! dotnet --list-runtimes | grep -q "Microsoft.NETCore.App 10."; then
  echo "Installing via brew cask dotnet-sdk..."
  brew install --cask dotnet-sdk || true
fi
export PATH="$HOME/.dotnet:$PATH"
export DOTNET_ROOT="$HOME/.dotnet"
dotnet --info || true

echo "=== 3. Install Build Tools ==="
brew install xcodegen zstd
pip3 install --break-system-packages fonttools capstone lz4 pillow

echo "=== 4. Unpack Preprocessed Kirby Assets ==="
mkdir -p build/kirby_shpkg build/patched_v65536 build/kirby_marker/mov/EventMovie
tar -xzf build_inputs/kirby_shpkg.tar.gz -C build/kirby_shpkg
tar -xzf build_inputs/kirby_patched.tar.gz -C build/patched_v65536
touch build/kirby_marker/mov/EventMovie/Ending.webm

echo "=== 5. Update Tool Lock & Header ==="
python3 dm/gfx/tools/tool_lock.py --update-lock
python3 dm/gfx/tools/dmsh_chain.py --header
cat dm/gfx/tools/dmsh_chain.lock

echo "=== 6. Compile Metal Shaders (dmsh_build.py) ==="
export DM_GAME="01004D300C5AE000"
export IOSOUT="build/ios/dmsh_b"
export DMSH_TARGETS="ios"
export J="4"
python3 dm/gfx/tools/dmsh_build.py build/kirby_shpkg build/shcache

echo "=== 7. Build Native iOS IPA (build_ipa.sh) ==="
export GAME="01004D300C5AE000"
export W="$PWD/build/kirby-work"
export PATCHED="$PWD/build/patched_v65536"
export MSL_IOS="$PWD/build/ios/dmsh_b"
export DM_COPY_ROMFS="NO"
export ROMFS="$PWD/build/kirby_marker"
export DM_SHOW_FPS="1"
export DM_DISPLAY_NAME="Kirby and the Forgotten Land"
export DM_APP_VERSION="1.1.0"
export DM_BUNDLE_ID="org.nxnative.01004d300c5ae000"
export DM_ICON="$PWD/build_inputs/icon.jpg"
export CONTROL="$PWD/build_inputs/control.nacp"
bash dm/ios/tools/build_ipa.sh "$PWD/KirbyAndTheForgottenLand.ipa"

echo "=== 8. Verify Result ==="
ls -lh KirbyAndTheForgottenLand.ipa
echo "Done!"
