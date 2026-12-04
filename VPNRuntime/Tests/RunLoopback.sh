#!/bin/bash
set -euo pipefail
if [[ "$#" != 2 ]]; then
    printf '%s\n' 'Usage: RunLoopback.sh <iPhone-simulator-id> <iPad-simulator-id>' >&2
    exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
authority="$(cd /app/app.RUWAC.iOS && pwd -P)"
case "$root" in
    "$authority"|"$authority"/.artifacts/*) ;;
    *) printf '%s\n' 'Run the VPN fixture through the RUWAC build authority.' >&2; exit 2 ;;
esac
umask 077
mkdir -p "$root/.artifacts"
run=$(mktemp -d "$root/.artifacts/loopback.XXXXXX")
cd "$run"
printf 'Fixture directory %s\n' "$run"
openssl=${RUWAC_VPN_TEST_OPENSSL:-$(command -v openssl)}
openvpn=${RUWAC_VPN_TEST_OPENVPN:-$(command -v openvpn)}
"$openssl" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days 1 \
    -subj '/CN=RUWAC Synthetic CA/' -addext 'basicConstraints=critical,CA:TRUE' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' -keyout ca.key -out ca.pem 2>certs.log
for identity in server client; do
    "$openssl" req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -subj "/CN=ruwac-test-$identity/" \
        -keyout "$identity.key" -out "$identity.csr" 2>>certs.log
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyAgreement\nextendedKeyUsage=%sAuth\n' "$identity" > "$identity.ext"
    "$openssl" x509 -req -in "$identity.csr" -CA ca.pem -CAkey ca.key -CAcreateserial \
        -extfile "$identity.ext" -days 1 -out "$identity.pem" 2>>certs.log
done
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator clang++ -isysroot "$sdk" -target arm64-apple-ios17.0-simulator -std=c++17 \
    -I "$root/VPNRuntime" "$root/VPNRuntime/Tests/OpenVPNLoopback.cpp" "$root/VPNBuild/libRUWACOpenVPNSimulator.a" -framework Foundation -framework UIKit -o loopback-client
xcrun vtool -show-build loopback-client | rg 'platform IOSSIMULATOR'
port=$(python3 - <<'PY'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
    listener.bind(("127.0.0.1", 0))
    print(listener.getsockname()[1])
PY
)
"$openvpn" --dev null --disable-dco --local 127.0.0.1 --port "$port" --proto tcp-server \
    --tls-server --dh none --ca ca.pem --cert server.pem --key server.key --remote-cert-tls client \
    --data-ciphers AES-256-GCM --auth SHA256 \
    --ifconfig-noexec --route-noexec --push 'topology subnet' --push 'ifconfig 10.77.0.2 255.255.255.0' \
    --push 'route 10.77.2.0 255.255.255.0' --persist-key --verb 3 --log server.log >server-stderr.log 2>&1 &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
for n in {1..100}; do
    kill -0 "$server_pid" || { tail -12 server.log server-stderr.log; exit 1; }
    if rg -q 'Listening for incoming TCP' server.log 2>/dev/null; then break; fi
    sleep 0.1
done
rg -q 'Listening for incoming TCP' server.log
for identity in accepted rejected; do
    server_name=ruwac-test-server
    if [[ "$identity" == rejected ]]; then server_name=wrong-fixture-name; fi
    {
        printf 'client\ndev tun\nproto tcp-client\nremote 127.0.0.1 %s\nremote-cert-tls server\nverify-x509-name %s name\ndata-ciphers AES-256-GCM\nauth SHA256\n' "$port" "$server_name"
        for section in ca cert key; do
            printf '<%s>\n' "$section"
            case "$section" in ca) cat ca.pem ;; cert) cat client.pem ;; key) cat client.key ;; esac
            printf '</%s>\n' "$section"
        done
    } > "$identity.ovpn"
done
for device in "$@"; do
    for identity in accepted rejected; do
        printf '%s %s\n' "$device" "$identity"
        xcrun simctl spawn "$device" "$run/loopback-client" "$run/$identity.ovpn" "$identity" | tee -a "$run/clients.log"
    done
done
[[ "$(rg -c 'connected=1, got settings=1, accepted settings=1, result=1' clients.log)" == 2 ]]
[[ "$(rg -c 'connected=0, got settings=0, accepted settings=0, result=0' clients.log)" == 2 ]]
[[ "$(rg -c 'VERIFY OK: depth=0, CN=ruwac-test-client' server.log)" == 2 ]]
[[ "$(rg -c 'TLS Error: TLS handshake failed' server.log)" == 2 ]]
printf '%s\n' 'Accepted and rejected server identities verified on both simulators.'
