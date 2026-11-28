#!/usr/bin/env bats
#
# wg-vpn against a real NetworkManager.
#
# Every other test mocks nmcli, and a mock only knows what its author knew.
# wg-vpn 0.2.0 shipped depending on a property NetworkManager doesn't have
# (connection.description): every mock answered for it, so every test
# passed, and on a real machine `up` failed on its first import and `down`
# never brought the VPN down. This suite runs wg-vpn's real calls against
# the real thing. Only sudo and ufw are mocked, and they only log.
#
# Run it with `make test-integration`: it starts its own NetworkManager, and
# refuses to anywhere it could see a real network (helpers/networkmanager.bash).

bats_require_minimum_version 1.7.0

load helpers/networkmanager

setup_file() {
    nm_require_isolation
    nm_start
}

teardown_file() {
    nm_stop
}

setup() {
    T="$BATS_TEST_TMPDIR"
    export XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state" NONINTERACTIVE=1 MOCK_LOG="$T/mock.log"
    mkdir -p "$XDG_CONFIG_HOME/wg-vpn" "$XDG_STATE_HOME/wg-vpn" "$T/bin"
    WGVPN_BIN="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)/wg-vpn"
    STATE_FILE="$XDG_STATE_HOME/wg-vpn/wg-vpn.state"

    printf 'WG_CONFIG_DIR="%s"\nWG_CONFIG_FILE="test-vpn.conf"\n' "$T" >"$XDG_CONFIG_HOME/wg-vpn/wg-vpn.conf"
    printf '192.168.0.0/16\n' >"$XDG_CONFIG_HOME/wg-vpn/subnets.list"
    # Keys from WireGuard's own documentation: valid, and nobody's
    cat >"$T/test-vpn.conf" <<CONF
[Interface]
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
Address = 10.2.0.2/32

[Peer]
PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=
AllowedIPs = 0.0.0.0/0
Endpoint = 198.51.100.1:51820
CONF

    local cmd
    for cmd in sudo ufw; do
        cat >"$T/bin/$cmd" <<MOCK
#!/usr/bin/env bash
echo "$cmd \$*" >>"$MOCK_LOG"
[[ "$cmd \$*" == "sudo ufw status" ]] && echo "Status: active"
[[ "$cmd \$*" == "sudo ufw status verbose" ]] &&
    printf 'Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
exit 0
MOCK
        chmod +x "$T/bin/$cmd"
    done
    export PATH="$T/bin:$PATH"

    nmcli connection delete test-vpn >/dev/null 2>&1 || true
}

# Without a WireGuard kernel the connection can't come up, so the run stops
# there and rolls back; everything before it is still checked against
# NetworkManager. With one (CI loads the module), it goes all the way.
@test "up and down use only what NetworkManager has, and leave nothing behind" {
    run "$WGVPN_BIN" up
    [[ "$output" != *"invalid property"* && "$output" != *"invalid field"* && "$output" != *"not allowed"* ]] || {
        printf 'NetworkManager refused something wg-vpn asked for:\n%s\n' "$output" >&2
        return 1
    }

    if ! nm_kernel_has_wireguard; then
        [ "$status" -ne 0 ]
        [[ "$output" == *"activation failed"* ]] || {
            printf 'up failed before it got to the connection:\n%s\n' "$output" >&2
            return 1
        }
        run ! nm_has_profile test-vpn # the rollback deleted what up imported
        return 0
    fi

    [ "$status" -eq 0 ] || {
        printf 'up failed:\n%s\n' "$output" >&2
        return 1
    }
    [ "$(nm_state test-vpn)" = activated ]
    [ "$(nmcli -g ipv4.dns-search connection show test-vpn)" = "~." ]
    [ "$(nmcli -g ipv4.dns-priority connection show test-vpn)" = "-1" ]

    run "$WGVPN_BIN" down
    [ "$status" -eq 0 ]
    run ! nm_has_profile test-vpn
}

@test "down brings down a connection up didn't import, and keeps its profile" {
    # A profile that was there before up: yours, or one an older wg-vpn left
    nm_active_stand_in test-vpn
    printf 'ENDPOINT_IP="198.51.100.1"\nENDPOINT_PORT="51820"\nCONNECTION_NAME="test-vpn"\nPREV_UFW_POLICY="allow"\nWG_IFACE="vtun0"\n' >"$STATE_FILE"
    [ "$(nm_state test-vpn)" = activated ]

    run "$WGVPN_BIN" down
    [ "$status" -eq 0 ] || {
        printf 'down failed:\n%s\n' "$output" >&2
        return 1
    }
    [ -z "$(nm_state test-vpn)" ] || {
        printf 'the VPN is still %s after down:\n%s\n' "$(nm_state test-vpn)" "$output" >&2
        return 1
    }
    nm_has_profile test-vpn
}

@test "down brings down, and deletes, the profile up imported" {
    nm_active_stand_in test-vpn
    printf 'ENDPOINT_IP="198.51.100.1"\nENDPOINT_PORT="51820"\nCONNECTION_NAME="test-vpn"\nCONNECTION_IMPORTED="1"\nPREV_UFW_POLICY="allow"\nWG_IFACE="vtun0"\n' >"$STATE_FILE"

    run "$WGVPN_BIN" down
    [ "$status" -eq 0 ]
    run ! nm_has_profile test-vpn
}

@test "status asks NetworkManager only for fields it has" {
    nm_active_stand_in test-vpn
    run "$WGVPN_BIN" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"GENERAL.STATE"*"activated"* ]] || {
        printf 'status did not show the connection:\n%s\n' "$output" >&2
        return 1
    }
}
