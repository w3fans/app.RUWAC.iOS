#include "client/ovpncli.hpp"

#include <cstddef>
#include <cstring>

extern "C" int ruwac_inspect_openvpn_profile(const unsigned char *contents, std::size_t contents_length,
                                         char *hostname, std::size_t hostname_capacity)
{
    if (!contents || !hostname || hostname_capacity == 0 || contents_length == 0 || contents_length > 1024 * 1024)
        return 0;
    try
    {
        openvpn::ClientAPI::Config config;
        config.content.assign(reinterpret_cast<const char *>(contents), contents_length);
        openvpn::ClientAPI::OpenVPNClientHelper parser;
        const auto result = parser.eval_config(config);
        if (result.error || result.externalPki || !result.autologin || result.privateKeyPasswordRequired ||
            result.vpnCa.empty() || result.remoteHost.empty() || result.remoteHost.size() >= hostname_capacity)
            return 0;
        std::memcpy(hostname, result.remoteHost.c_str(), result.remoteHost.size() + 1);
        return 1;
    }
    catch (...)
    {
        return 0;
    }
}
