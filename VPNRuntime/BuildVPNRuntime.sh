#!/bin/bash
set -euo pipefail

root="$(pwd -P)"
authority="$(cd /app/app.RUWAC.iOS && pwd -P)"
case "$root" in
    "$authority"|"$authority"/.artifacts/*) ;;
    *) printf '%s\n' 'Build the VPN runtime through the RUWAC build authority.' >&2; exit 2 ;;
esac
bridge="$root/VPNRuntime"
[[ -s "$bridge/OpenVPNClientBridge.mm" && -s "$bridge/OpenVPNClientBridge.h" ]]
[[ "$#" == 0 || ( "$#" == 1 && "$1" == --ensure ) ]] || {
    printf '%s\n' 'Usage: BuildVPNRuntime.sh [--ensure]' >&2
    exit 2
}
umask 077
downloads="$root/.artifacts/vpn-build"
products="$root/VPNBuild"
mkdir -p "$downloads" "$products"
receipt="$products/receipt"
inputs=$(
    {
        xcodebuild -version
        xcrun --sdk iphoneos --show-sdk-build-version
        xcrun --sdk iphonesimulator --show-sdk-build-version
        cd "$bridge"
        shasum -a 256 BuildVPNRuntime.sh InspectOpenVPNProfile.cpp OpenVPNClientBridge.h OpenVPNClientBridge.mm ValidateVPNIdentity.c
    } | shasum -a 256 | cut -d' ' -f1
)
if [[ "${1:-}" == --ensure && -s "$receipt" && "$(head -n 1 "$receipt")" == "$inputs" ]] &&
    (cd "$products" && tail -n +2 receipt | shasum -a 256 -c -s); then
    exit 0
fi
work=$(mktemp -d "$downloads/run.XXXXXX")
openssl_version=3.5.10
openssl_sha=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
openvpn_version=3.11.7
openvpn_commit=18edfae7e7fd8051c93bd4746ec69be91eb02dbb
asio_sha=a5d6e597e5611b7293375965f37c09cb73e27639ebdda6163557fab8bbff2ddbb301080ad86ff7f97e8ed8454da25176385cfc43103447a4a04e35a9c41aec3e

checked_archive() {
    local url="$1" file="$2" bits="$3" checksum="$4"
    local staging="$work/$(basename "$file")"
    if [[ ! -s "$file" ]]; then
        curl --fail --location --silent --show-error --max-time 180 "$url" --output "$staging"
        [[ "$(shasum -a "$bits" "$staging" | cut -d' ' -f1)" == "$checksum" ]]
        mv "$staging" "$file"
    fi
    [[ "$(shasum -a "$bits" "$file" | cut -d' ' -f1)" == "$checksum" ]]
}

tls_archive="$downloads/openssl-$openssl_version.tar.gz"
asio_archive="$downloads/asio-1-24-0.tar.gz"
openssl_url="https://github.com/openssl/openssl/releases/download/openssl-$openssl_version/openssl-$openssl_version.tar.gz"
checked_archive "$openssl_url" "$tls_archive" 256 "$openssl_sha"
checked_archive 'https://codeload.github.com/chriskohlhoff/asio/tar.gz/refs/tags/asio-1-24-0' "$asio_archive" 512 "$asio_sha"
git clone --quiet --depth 1 --branch "release/$openvpn_version" https://github.com/OpenVPN/openvpn3.git "$work/openvpn3"
[[ "$(git -C "$work/openvpn3" rev-parse HEAD)" == "$openvpn_commit" ]]
mkdir "$work/asio"
tar -xzf "$asio_archive" --strip-components=1 -C "$work/asio"
for patch_file in "$work"/openvpn3/deps/asio/patches/*.patch; do
    patch -d "$work/asio" -p1 < "$patch_file"
done

build_slice() {
    local sdk="$1" target="$2" tls_target="$3" name="$4"
    local slice="$work/$sdk"
    mkdir -p "$slice/tls"
    tar -xzf "$tls_archive" --strip-components=1 -C "$slice/tls"
    (
        cd "$slice/tls"
        export IPHONEOS_DEPLOYMENT_TARGET=17.0
        perl Configure "$tls_target" --prefix="$slice/install" no-shared no-tests no-apps no-docs no-module "-target $target"
        make -j3 build_libs
    ) > "$slice/openssl.log" 2>&1 || { tail -16 "$slice/openssl.log"; return 1; }
    local sysroot
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    local common=(-isysroot "$sysroot" -target "$target" -fapplication-extension -O2 -fvisibility=hidden)
    local cpp=(-x objective-c++ -std=c++17 -DASIO_STANDALONE -DUSE_ASIO -DUSE_OPENSSL
        -I"$work/openvpn3" -I"$work/asio/asio/include" -I"$slice/tls/include")
    xcrun clang++ "${common[@]}" "${cpp[@]}" -c "$work/openvpn3/client/ovpncli.cpp" -o "$slice/core.o"
    xcrun clang++ "${common[@]}" "${cpp[@]}" -c "$work/openvpn3/openvpn/crypto/data_epoch.cpp" -o "$slice/epoch.o"
    xcrun clang++ "${common[@]}" "${cpp[@]}" -c "$bridge/InspectOpenVPNProfile.cpp" -o "$slice/inspect.o"
    xcrun clang++ "${common[@]}" "${cpp[@]}" -c "$bridge/OpenVPNClientBridge.mm" -o "$slice/bridge.o"
    xcrun clang "${common[@]}" -I"$slice/tls/include" -c "$bridge/ValidateVPNIdentity.c" -o "$slice/identity.o"
    local library="$work/libRUWACOpenVPN$name.a"
    xcrun libtool -static -o "$library" "$slice/core.o" "$slice/epoch.o" "$slice/inspect.o" "$slice/bridge.o" "$slice/identity.o" "$slice/tls/libssl.a" "$slice/tls/libcrypto.a"
    [[ "$(lipo -archs "$library")" == arm64 ]]
}

build_slice iphoneos arm64-apple-ios17.0 ios64-xcrun Device
build_slice iphonesimulator arm64-apple-ios17.0-simulator iossimulator-arm64-xcrun Simulator
printf '%s\n' "$inputs" > "$work/receipt"
(cd "$work" && shasum -a 256 libRUWACOpenVPNDevice.a libRUWACOpenVPNSimulator.a) >> "$work/receipt"
mv "$work/libRUWACOpenVPNDevice.a" "$work/libRUWACOpenVPNSimulator.a" "$products/"
mv "$work/receipt" "$receipt"
printf '%s\n' "$work"
