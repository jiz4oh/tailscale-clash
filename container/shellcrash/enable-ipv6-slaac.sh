#!/bin/sh
# Enable IPv6 SLAAC on container eth* interfaces even when IPv6 forwarding=1
# and even when Docker attaches an IPv4-only macvlan (which sets eth0.disable_ipv6=1).
set -eu

for path in /proc/sys/net/ipv6/conf/eth*; do
    [ -d "$path" ] || continue
    iface="${path##*/}"
    sysctl -w \
        "net.ipv6.conf.${iface}.disable_ipv6=0" \
        "net.ipv6.conf.${iface}.accept_ra=2" \
        "net.ipv6.conf.${iface}.autoconf=1" >/dev/null 2>&1 || true
done
