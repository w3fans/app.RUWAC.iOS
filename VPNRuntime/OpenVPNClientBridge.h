#ifndef RUWAC_OPENVPN_CLIENT_BRIDGE_H
#define RUWAC_OPENVPN_CLIENT_BRIDGE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RuwacVPNClient RuwacVPNClient;

typedef struct {
    const char *address;
    int prefix;
} RuwacVPNPrefix;

typedef struct {
    const char *remote_address;
    const RuwacVPNPrefix *addresses;
    size_t address_count;
    const RuwacVPNPrefix *included_routes;
    size_t included_route_count;
    const RuwacVPNPrefix *excluded_routes;
    size_t excluded_route_count;
    const char *const *dns_servers;
    size_t dns_server_count;
    const char *const *dns_domains;
    size_t dns_domain_count;
    int mtu;
} RuwacVPNNetworkSettings;

typedef struct {
    void *owner;
    int (*establish)(void *owner, const RuwacVPNNetworkSettings *settings);
    void (*teardown)(void *owner);
    void (*connected)(void *owner);
} RuwacVPNCallbacks;

RuwacVPNClient *ruwac_vpn_create(RuwacVPNCallbacks callbacks);
int ruwac_vpn_run(RuwacVPNClient *client, const unsigned char *profile, size_t length);
void ruwac_vpn_stop(RuwacVPNClient *client);
void ruwac_vpn_destroy(RuwacVPNClient *client);
int ruwac_inspect_openvpn_profile(const unsigned char *contents, size_t contents_length,
                                char *hostname, size_t hostname_capacity);
int ruwac_validate_vpn_identity(const unsigned char *certificate, size_t certificate_length,
                                const unsigned char *private_key, size_t key_length);
int ruwac_validate_vpn_authorities(const unsigned char *authorities, size_t authorities_length);

#ifdef __cplusplus
}
#endif

#endif
