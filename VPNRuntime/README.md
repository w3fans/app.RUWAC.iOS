# RUWAC VPN runtime

XcodeGen calls the pinned runtime builder on the RUWAC build authority. Run `bash VPNRuntime/BuildVPNRuntime.sh` there to rebuild it explicitly. The builder reuses matching local libraries, checks archived dependencies, pins the OpenVPN 3 Core commit and emits separate arm64 iPhoneOS and iOS Simulator libraries under `VPNBuild/`. Both slices target iOS 17. The source and rebuild logs remain in the local build artifacts directory.

- OpenVPN 3 Core 3.11.7 uses the MPL 2.0 option in the upstream license. The pinned source is https://github.com/OpenVPN/openvpn3/tree/18edfae7e7fd8051c93bd4746ec69be91eb02dbb.
- Asio 1.24.0 is under Boost Software License 1.0. The official OpenVPN-pinned compatibility patches apply to https://github.com/chriskohlhoff/asio/tree/asio-1-24-0.
- OpenSSL 3.5.10 is under Apache License 2.0. Its source is https://github.com/openssl/openssl/releases/tag/openssl-3.5.10.

The app and packet tunnel extension share the marketing version and build number in the XcodeGen project settings. The release controller reads those values from `settings.base` when signing the VPN variant. Use the existing release intent to advance them.

Keep generated libraries, downloaded source archives, certificates and private setup fixtures outside release Git. Include the third-party licenses and covered source references in any distribution using this runtime.

Use `bash VPNRuntime/Tests/RunLoopback.sh <iPhone-simulator-id> <iPad-simulator-id>` to verify the compiled simulator runtime against an installed OpenVPN server and OpenSSL CLI. The server binds to loopback with a null device. Fresh synthetic certificates validate connection, pushed settings, and refusal when the server identity differs. The simulator packet sink uses a socket pair. Physical tunnel routing and Apple Network Extension provisioning require their own acceptance.
