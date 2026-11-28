bats_require_minimum_version 1.5.0
setup_mocks() {
    # Create an isolated environment for config and state
    export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
    export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
    export NONINTERACTIVE=1
    mkdir -p "$XDG_CONFIG_HOME/wg-vpn" "$XDG_STATE_HOME/wg-vpn"

    # Create dummy wg-vpn.conf so script passes init checks
    cat >"$XDG_CONFIG_HOME/wg-vpn/wg-vpn.conf" <<EOF
WG_CONFIG_DIR="$BATS_TEST_TMPDIR"
WG_CONFIG_FILE="test-vpn.conf"
EOF

    # dummy wg config
    touch "$BATS_TEST_TMPDIR/test-vpn.conf"
    cat >"$BATS_TEST_TMPDIR/test-vpn.conf" <<EOF
[Interface]
PrivateKey = dummyprivatekey=
Address = 10.0.0.2/32

[Peer]
PublicKey = dummypublickey=
Endpoint = 198.51.100.1:51820
EOF

    # Set up mock bin dir
    export MOCK_BIN_DIR="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$MOCK_BIN_DIR"
    export PATH="$MOCK_BIN_DIR:$PATH"

    export MOCK_LOG="$BATS_TEST_TMPDIR/mock.log"
    touch "$MOCK_LOG"

    # nmcli behaves like NetworkManager (see test/mocks/nmcli.bash), with its
    # profiles here
    export MOCK_NM_DIR="$BATS_TEST_TMPDIR/networkmanager"
    cp "$BATS_TEST_DIRNAME/mocks/nmcli.bash" "$MOCK_BIN_DIR/nmcli"
    chmod +x "$MOCK_BIN_DIR/nmcli"

    # The rest only log
    for cmd in sudo ufw flock sysctl ip; do
        cat <<EOF >"$MOCK_BIN_DIR/$cmd"
#!/usr/bin/env bash
echo "$cmd \$*" >> "$MOCK_LOG"
# Fake ufw reporting itself active so check_ufw_active doesn't trip
# the interactive "enable UFW?" prompt during tests.
if [[ "$cmd" == "sudo" && "\$*" == "ufw status" ]]; then
    echo "Status: active"
fi
if [[ "$cmd" == "sudo" && "\$*" == "ufw status verbose" ]]; then
    echo "Status: active"
    echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
fi
EOF
        chmod +x "$MOCK_BIN_DIR/$cmd"
    done
}

# Assert a substring appears in the mock log
assert_log() {
    local target="$1"
    if ! grep -qF -- "$target" "$MOCK_LOG"; then
        echo "ERROR: expected log entry not found: $target" >&3
        echo "--- Mock Log Contents ---" >&3
        cat "$MOCK_LOG" >&3
        return 1
    fi
}

# Assert a substring does NOT appear
assert_not_log() {
    local target="$1"
    if grep -qF -- "$target" "$MOCK_LOG"; then
        echo "ERROR: unexpected log entry found: $target" >&3
        echo "--- Mock Log Contents ---" >&3
        cat "$MOCK_LOG" >&3
        return 1
    fi
}

assert_log_order() {
    local first="$1" second="$2"
    local l1 l2
    l1=$(grep -nF -- "$first" "$MOCK_LOG" | head -1 | cut -d: -f1) # could return specific errors
    l2=$(grep -nF -- "$second" "$MOCK_LOG" | head -1 | cut -d: -f1)
    [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ]
}

## A connection profile NetworkManager already has, as one you made yourself,
#  or one an older wg-vpn imported, would be
#  USAGE: nm_profile <name> [active] [ipv6]
nm_profile() {
    mkdir -p "$MOCK_NM_DIR/profiles" "$MOCK_NM_DIR/active"
    if [[ "${3:-}" == ipv6 ]]; then
        echo manual >"$MOCK_NM_DIR/profiles/$1"
    else
        echo disabled >"$MOCK_NM_DIR/profiles/$1"
    fi
    [[ "${2:-}" == active ]] && touch "$MOCK_NM_DIR/active/$1"
    return 0
}

## What NetworkManager is left with. (A bare `! cmd` never fails a bats test:
#  set -e ignores a negated command, so these return failure instead.)
assert_active() {
    [[ -f "$MOCK_NM_DIR/active/$1" ]] || {
        echo "ERROR: connection $1 is not active" >&3
        return 1
    }
}
assert_not_active() {
    [[ ! -f "$MOCK_NM_DIR/active/$1" ]] || {
        echo "ERROR: connection $1 is still active" >&3
        return 1
    }
}
assert_profile() {
    [[ -f "$MOCK_NM_DIR/profiles/$1" ]] || {
        echo "ERROR: NetworkManager has no profile $1" >&3
        return 1
    }
}
assert_no_profile() {
    [[ ! -f "$MOCK_NM_DIR/profiles/$1" ]] || {
        echo "ERROR: NetworkManager still has the profile $1" >&3
        return 1
    }
}
