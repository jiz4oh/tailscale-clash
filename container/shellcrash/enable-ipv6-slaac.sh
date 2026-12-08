#!/bin/sh
# Remove Docker's dummy ULA default IPv6 route (fd00:131::1) via NET_ADMIN netlink
# so outbound IPv6 uses the live SLAAC RA default route (fe80::... from upstream router),
# and remove the dummy ULA address if a global SLAAC address is present.
# Note: accept_ra=2 and autoconf=1 are applied at netns creation via compose sysctls.
set -eu

DUMMY_GW="${DUMMY_IPV6_GW:-fd00:131::1}"

# Wait briefly for Docker to finish attaching eth0 and installing its dummy default route
for _ in 1 2 3 4 5; do
    if ip -6 route show default | grep -q "via ${DUMMY_GW}"; then
        ip -6 route del default via "$DUMMY_GW" dev eth0 2>/dev/null || true
        break
    fi
    sleep 1
done
