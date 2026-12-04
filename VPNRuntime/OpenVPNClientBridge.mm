#include "OpenVPNClientBridge.h"
#include "client/ovpncli.hpp"

#include <atomic>
#include <new>
#include <string>
#include <utility>
#include <vector>

namespace {
using Prefixes = std::vector<std::pair<std::string, int>>;

std::vector<RuwacVPNPrefix> view_of(const Prefixes &source)
{
    std::vector<RuwacVPNPrefix> output;
    output.reserve(source.size());
    for (const auto &[address, length] : source)
        output.push_back({address.c_str(), length});
    return output;
}

std::vector<const char *> view_of(const std::vector<std::string> &source)
{
    std::vector<const char *> output;
    output.reserve(source.size());
    for (const auto &value : source)
        output.push_back(value.c_str());
    return output;
}
}

struct RuwacVPNClient final : openvpn::ClientAPI::OpenVPNClient {
    explicit RuwacVPNClient(RuwacVPNCallbacks requested) : callbacks(requested) {}

    bool tun_builder_new() override {
        remote_address.clear();
        addresses.clear();
        included.clear();
        excluded.clear();
        dns_servers.clear();
        dns_domains.clear();
        mtu = 1500;
        unsupported_settings = false;
        return !stopping;
    }

    bool tun_builder_set_layer(int layer) override { return layer == 3; }
    bool tun_builder_set_remote_address(const std::string &address, bool) override {
        remote_address = address;
        return !address.empty();
    }
    bool tun_builder_add_address(const std::string &address, int prefix, const std::string &,
                                 bool, bool) override {
        addresses.emplace_back(address, prefix);
        return true;
    }
    bool tun_builder_add_route(const std::string &address, int prefix, int, bool) override {
        included.emplace_back(address, prefix);
        return true;
    }
    bool tun_builder_exclude_route(const std::string &address, int prefix, int, bool) override {
        excluded.emplace_back(address, prefix);
        return true;
    }
    bool tun_builder_reroute_gw(bool ipv4, bool ipv6, unsigned int) override {
        if (ipv4) included.emplace_back("0.0.0.0", 0);
        if (ipv6) included.emplace_back("::", 0);
        return true;
    }
    bool tun_builder_set_mtu(int value) override {
        mtu = value;
        return true;
    }
    bool tun_builder_set_session_name(const std::string &) override { return true; }
    bool tun_builder_set_allow_family(int, bool allow) override {
        if (!allow) unsupported_settings = true;
        return allow;
    }

    bool tun_builder_set_dns_options(const openvpn::DnsOptions &options) override {
        for (const auto &[priority, server] : options.servers) {
            (void)priority;
            if (!server.domains.empty() || !server.sni.empty() ||
                (server.dnssec != openvpn::DnsServer::Security::Unset &&
                 server.dnssec != openvpn::DnsServer::Security::No) ||
                (server.transport != openvpn::DnsServer::Transport::Unset &&
                 server.transport != openvpn::DnsServer::Transport::Plain)) {
                unsupported_settings = true;
                return false;
            }
            for (const auto &address : server.addresses) {
                if (address.port != 0 && address.port != 53) {
                    unsupported_settings = true;
                    return false;
                }
                dns_servers.push_back(address.address);
            }
        }
        for (const auto &entry : options.search_domains)
            dns_domains.push_back(entry.domain);
        return true;
    }

    int tun_builder_establish() override {
        if (unsupported_settings || stopping || remote_address.empty() || addresses.empty())
            return -1;
        const auto assigned = view_of(addresses);
        const auto routes = view_of(included);
        const auto exceptions = view_of(excluded);
        const auto nameservers = view_of(dns_servers);
        const auto domains = view_of(dns_domains);
        RuwacVPNNetworkSettings settings{
            remote_address.c_str(), assigned.data(), assigned.size(),
            routes.data(), routes.size(), exceptions.data(), exceptions.size(),
            nameservers.data(), nameservers.size(), domains.data(), domains.size(), mtu
        };
        return callbacks.establish(callbacks.owner, &settings);
    }

    void tun_builder_teardown(bool) override { callbacks.teardown(callbacks.owner); }
    bool pause_on_connection_timeout() override { return false; }
    void event(const openvpn::ClientAPI::Event &event) override {
        if (stopping) {
            stop();
        } else if (event.name == "CONNECTED") {
            connected_once = true;
            callbacks.connected(callbacks.owner);
        }
    }
    void acc_event(const openvpn::ClientAPI::AppCustomControlMessageEvent &) override {}
    void log(const openvpn::ClientAPI::LogInfo &) override {}
    void external_pki_cert_request(openvpn::ClientAPI::ExternalPKICertRequest &request) override { request.error = true; }
    void external_pki_sign_request(openvpn::ClientAPI::ExternalPKISignRequest &request) override { request.error = true; }

    RuwacVPNCallbacks callbacks;
    std::atomic<bool> stopping{false};
    std::atomic<bool> connected_once{false};

private:
    std::string remote_address;
    Prefixes addresses;
    Prefixes included;
    Prefixes excluded;
    std::vector<std::string> dns_servers;
    std::vector<std::string> dns_domains;
    int mtu = 1500;
    bool unsupported_settings = false;
};

RuwacVPNClient *ruwac_vpn_create(RuwacVPNCallbacks callbacks)
{
    if (!callbacks.owner || !callbacks.establish || !callbacks.teardown || !callbacks.connected)
        return nullptr;
    try { return new RuwacVPNClient(callbacks); } catch (...) { return nullptr; }
}

int ruwac_vpn_run(RuwacVPNClient *client, const unsigned char *profile, size_t length)
{
    if (!client || !profile || length == 0 || length > 1024 * 1024)
        return 0;
    try {
        openvpn::ClientAPI::Config config;
        config.content.assign(reinterpret_cast<const char *>(profile), length);
        config.compressionMode = "no";
        config.connTimeout = 30;
        config.tunPersist = false;
        const auto decision = client->eval_config(config);
        if (decision.error || decision.externalPki || !decision.autologin ||
            decision.privateKeyPasswordRequired || decision.vpnCa.empty() || client->stopping)
            return 0;
        client->connected_once = false;
        const auto result = client->connect();
        return !result.error && client->connected_once ? 1 : 0;
    } catch (...) {
        return 0;
    }
}

void ruwac_vpn_stop(RuwacVPNClient *client)
{
    if (client && !client->stopping.exchange(true)) client->stop();
}

void ruwac_vpn_destroy(RuwacVPNClient *client) { delete client; }
