#include "OpenVPNClientBridge.h"

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <mutex>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

struct TestState {
    std::mutex lock;
    std::condition_variable changed;
    bool connected = false;
    bool finished = false;
    bool receivedSettings = false;
    bool acceptedSettings = false;
    int packetPeer = -1;
    int result = 0;
};

static bool contains_prefix(const RuwacVPNPrefix *entries, size_t count, const char *address, int prefix)
{
    for (size_t i = 0; i != count; ++i) {
        if (entries[i].address && std::strcmp(entries[i].address, address) == 0 && entries[i].prefix == prefix)
            return true;
    }
    return false;
}

static int establish(void *owner, const RuwacVPNNetworkSettings *settings)
{
    auto &state = *static_cast<TestState *>(owner);
    std::lock_guard guard(state.lock);
    state.receivedSettings = true;
    const bool destination = settings->remote_address && std::strcmp(settings->remote_address, "127.0.0.1") == 0;
    const bool address = contains_prefix(settings->addresses, settings->address_count, "10.77.0.2", 24);
    const bool route = contains_prefix(settings->included_routes, settings->included_route_count, "10.77.2.0", 24);
    state.acceptedSettings = destination && address && route && settings->mtu >= 1280;
    std::printf("Delivered synthetic network settings, endpoint=%d, address=%d, route=%d, MTU=%d\n",
                destination, address, route, settings->mtu);
    if (!state.acceptedSettings)
        return -1;
    int endpoints[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, endpoints) == -1)
        return -1;
    state.packetPeer = endpoints[1];
    return endpoints[0];
}

static void teardown(void *owner)
{
    auto &state = *static_cast<TestState *>(owner);
    std::lock_guard guard(state.lock);
    if (state.packetPeer != -1) {
        close(state.packetPeer);
        state.packetPeer = -1;
    }
}

static void connected(void *owner)
{
    auto &state = *static_cast<TestState *>(owner);
    std::lock_guard guard(state.lock);
    state.connected = true;
    state.changed.notify_one();
}

int main(int argc, char **argv)
{
    if (argc != 3)
        return 2;
    const bool expectConnection = std::strcmp(argv[2], "accepted") == 0;
    std::ifstream input(argv[1], std::ios::binary);
    const std::vector<unsigned char> profile((std::istreambuf_iterator<char>(input)),
                                              std::istreambuf_iterator<char>());
    char hostname[256];
    if (!ruwac_inspect_openvpn_profile(profile.data(), profile.size(), hostname, sizeof(hostname)) ||
        std::strcmp(hostname, "127.0.0.1") != 0)
        return 3;
    TestState state;
    auto *client = ruwac_vpn_create({ &state, establish, teardown, connected });
    if (!client)
        return 4;
    std::thread worker([&] {
        const int result = ruwac_vpn_run(client, profile.data(), profile.size());
        std::lock_guard guard(state.lock);
        state.result = result;
        state.finished = true;
        state.changed.notify_one();
    });
    {
        std::unique_lock lock(state.lock);
        state.changed.wait_for(lock, std::chrono::seconds(expectConnection ? 14 : 35), [&] {
            return state.connected || state.finished;
        });
    }
    ruwac_vpn_stop(client);
    worker.join();
    ruwac_vpn_destroy(client);
    teardown(&state);
    std::printf("connected=%d, got settings=%d, accepted settings=%d, result=%d\n",
                state.connected, state.receivedSettings, state.acceptedSettings, state.result);
    if (expectConnection)
        return state.connected && state.acceptedSettings ? 0 : 5;
    return !state.connected && !state.receivedSettings && state.result == 0 ? 0 : 6;
}
