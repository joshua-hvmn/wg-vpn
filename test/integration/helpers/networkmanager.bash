#!/usr/bin/env bash
# shellcheck shell=bash
#
# A real NetworkManager, of this machine's own, on a private D-Bus.
#
# It manages every interface it can see, so it must never see a real one:
# nm_require_isolation refuses to start it anywhere but in a network
# namespace with nothing in it but lo, such as the integration container
# (`docker run --network none`).

nm_require_isolation() {
    [[ "$EUID" -eq 0 ]] || {
        printf 'networkmanager: must run as root (it starts NetworkManager)\n' >&2
        return 1
    }
    local tool
    for tool in NetworkManager nmcli dbus-daemon; do
        command -v "$tool" >/dev/null 2>&1 || {
            printf 'networkmanager: %s is not installed; see test/integration/Dockerfile\n' "$tool" >&2
            return 1
        }
    done
    local links
    links=$(ip -o link show | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' | grep -vx lo || true)
    [[ -z "$links" ]] || {
        printf 'networkmanager: refusing to start NetworkManager next to these interfaces:\n%s\n' "$links" >&2
        printf 'networkmanager: run this suite through make test-integration, in its container\n' >&2
        return 1
    }
}

nm_start() {
    local dir="$BATS_FILE_TMPDIR/nm"
    mkdir -p "$dir/connections" "$dir/conf.d" "$dir/system-conf.d"

    cat >"$dir/bus.conf" <<CONF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path=$dir/bus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/>
    <allow own="*"/>
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
  </policy>
</busconfig>
CONF
    cat >"$dir/NetworkManager.conf" <<CONF
[main]
plugins=keyfile
auth-polkit=false
no-auto-default=*
[keyfile]
path=$dir/connections
[logging]
level=WARN
CONF

    export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$dir/bus"
    dbus-daemon --config-file="$dir/bus.conf" --fork --nopidfile --print-pid >"$dir/dbus.pid"
    NetworkManager --no-daemon --config="$dir/NetworkManager.conf" \
        --config-dir="$dir/conf.d" --system-config-dir="$dir/system-conf.d" \
        >"$dir/NetworkManager.log" 2>&1 &
    echo "$!" >"$dir/NetworkManager.pid"

    for _ in $(seq 100); do
        nmcli -t general status >/dev/null 2>&1 && return 0
        sleep 0.1
    done
    printf 'networkmanager: NetworkManager did not start:\n%s\n' "$(cat "$dir/NetworkManager.log")" >&2
    return 1
}

nm_stop() {
    local dir="$BATS_FILE_TMPDIR/nm" pid
    for pid in "$dir/NetworkManager.pid" "$dir/dbus.pid"; do
        [[ -f "$pid" ]] && kill "$(cat "$pid")" 2>/dev/null
    done
    return 0
}

## Can this kernel make WireGuard interfaces? Without, `nmcli connection up`
#  of a WireGuard profile fails, and so must `wg-vpn up`.
nm_kernel_has_wireguard() {
    ip link add wgvpn-probe type wireguard 2>/dev/null || return 1
    ip link del wgvpn-probe
}

nm_state() {
    nmcli -g GENERAL.STATE connection show "$1" 2>/dev/null
}

nm_has_profile() {
    nmcli -g connection.id connection show "$1" >/dev/null 2>&1
}

## An active connection named like the WireGuard one, for tests that need the
#  VPN to be up without a WireGuard kernel. A veth pair NetworkManager makes
#  itself: it brings any type of connection down the same way.
nm_active_stand_in() {
    nmcli connection add type veth con-name "$1" ifname vtun0 veth.peer vtun1 \
        ipv4.method manual ipv4.addresses 10.2.0.2/32 ipv6.method disabled >/dev/null &&
        nmcli connection up "$1" >/dev/null
}
