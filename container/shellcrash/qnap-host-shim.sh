#!/bin/sh
set -eu

: "${PARENT_IFACE:?}" "${SHELLCRASH_IP:?}" "${QNAP_HOST_SHIM_IP:?}" "${QNAP_SHIM_IFACE:?}"
bridge_global=/host-bridge-nf-call-iptables

# Global=1 overrides per-bridge=0; protect the other bridges before clearing it.
maintain_bridge_filtering() {
    test -f "/sys/class/net/$PARENT_IFACE/bridge/nf_call_iptables"
    for setting in /sys/class/net/*/bridge/nf_call_iptables; do
        test -f "$setting" || continue
        bridge=${setting#/sys/class/net/}
        bridge=${bridge%%/*}
        test "$bridge" != "$PARENT_IFACE" || continue
        if test "$(cat "$setting")" != 1; then
            ip link set dev "$bridge" type bridge nf_call_iptables 1
        fi
    done
    if test "$(cat "/sys/class/net/$PARENT_IFACE/bridge/nf_call_iptables")" != 0; then
        ip link set dev "$PARENT_IFACE" type bridge nf_call_iptables 0
    fi
    if test "$(cat "$bridge_global")" != 0; then
        printf '0\n' > "$bridge_global"
        echo "IPv4 bridge filtering moved to individual bridges; $PARENT_IFACE bypasses host netfilter"
    fi
}

cleanup() {
    trap - EXIT TERM INT
    # Keep bridge filtering enabled if maintenance stops or a command fails.
    printf '1\n' > "$bridge_global" || true
    ip route del "$SHELLCRASH_IP/32" dev "$QNAP_SHIM_IFACE" 2>/dev/null || true
    ip link del "$QNAP_SHIM_IFACE" 2>/dev/null || true
}

test -w "$bridge_global"
trap cleanup EXIT
trap 'exit 0' TERM INT
while ! ip link show "$PARENT_IFACE" >/dev/null 2>&1; do sleep 2; done
maintain_bridge_filtering
if ip link show "$QNAP_SHIM_IFACE" >/dev/null 2>&1; then ip link del "$QNAP_SHIM_IFACE"; fi
ip link add "$QNAP_SHIM_IFACE" link "$PARENT_IFACE" type macvlan mode bridge
ip addr replace "$QNAP_HOST_SHIM_IP/32" dev "$QNAP_SHIM_IFACE"
ip link set "$QNAP_SHIM_IFACE" up
ip route replace "$SHELLCRASH_IP/32" dev "$QNAP_SHIM_IFACE" src "$QNAP_HOST_SHIM_IP"
while :; do
    maintain_bridge_filtering
    sleep 2 &
    wait "$!"
done
