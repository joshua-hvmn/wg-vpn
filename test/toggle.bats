setup() {
	load 'test_helper'
	setup_mocks
}

teardown() {
	:
}

@test "wg-vpn up applies ufw killswitch and starts nmcli" {
	: >"$MOCK_LOG"
	run ./wg-vpn up
	if [ "$status" -ne 0 ]; then
		echo "--- wg-vpn up failed with status $status ---" >&3
		echo "Output: $output" >&3
		echo "Mock log:" >&3
		cat "$MOCK_LOG" >&3
	fi
	[ "$status" -eq 0 ]

	assert_log "nmcli connection import type wireguard"
	assert_log "sudo ufw default deny outgoing"
	assert_log "sudo ufw allow out to 198.51.100.1 port 51820 proto udp"
	assert_log "sudo ufw allow out to 10.0.0.0/8"
	assert_log "sudo ufw allow out to 172.16.0.0/12"
	assert_log "sudo ufw allow out to 192.168.0.0/16"
	assert_log "nmcli connection up test-vpn"
	assert_log_order "sudo ufw default deny outgoing" "nmcli connection up test-vpn"
	assert_log "sudo ufw allow out on wg0"
}

@test "wg-vpn down restores previous network state" {
	: >"$MOCK_LOG"
	mkdir -p "$XDG_STATE_HOME/wg-vpn"
	nm_profile test-vpn active
	cat >"$XDG_STATE_HOME/wg-vpn/wg-vpn.state" <<EOF
ENDPOINT_IP="198.51.100.1"
ENDPOINT_PORT="51820"
CONNECTION_NAME="test-vpn"
CONNECTION_IMPORTED="1"
WG_IFACE="wg0"
PREV_UFW_POLICY="allow"
ALLOWED_SUBNET="192.168.1.0/24"
EOF

	run ./wg-vpn down
	if [ "$status" -ne 0 ]; then
		echo "--- wg-vpn down failed with status $status ---" >&3
		echo "Output: $output" >&3
		echo "Mock log:" >&3
		cat "$MOCK_LOG" >&3
	fi
	[ "$status" -eq 0 ]

	assert_log "nmcli connection delete test-vpn"
	assert_log "sudo ufw delete allow out to 198.51.100.1 port 51820 proto udp"
	assert_log "sudo ufw delete allow out to 192.168.1.0/24"
	assert_log "sudo ufw default allow outgoing"
	assert_not_active test-vpn
	assert_no_profile test-vpn
}

@test "wg-vpn triggers rollback if nmcli up fails" {
	: >"$MOCK_LOG"
	export MOCK_NMCLI_UP_EXIT=4 # what nmcli says when activation fails

	run ./wg-vpn up
	if [ "$status" -ne 1 ]; then
		echo "--- wg-vpn up expected status 1 but got $status ---" >&3
		echo "Output: $output" >&3
		echo "Mock log:" >&3
		cat "$MOCK_LOG" >&3
	fi
	[ "$status" -eq 1 ]

	assert_log "nmcli connection delete test-vpn"
	assert_log "sudo ufw default allow outgoing"
	assert_no_profile test-vpn
}

@test "wg-vpn up refuses a hostname endpoint before touching the firewall" {
	: >"$MOCK_LOG"
	sed -i 's/^Endpoint = .*/Endpoint = vpn.example.com:51820/' "$BATS_TEST_TMPDIR/test-vpn.conf"

	run ./wg-vpn up
	[ "$status" -eq 1 ]
	[[ "$output" == *"Endpoint 'vpn.example.com'"*"is a hostname"* ]]
	assert_not_log "sudo ufw allow out"
	assert_not_log "sudo ufw default deny outgoing"
}

@test "wg-vpn down without a state file restores the policy even if the config is unusable" {
	: >"$MOCK_LOG"
	: >"$XDG_CONFIG_HOME/wg-vpn/wg-vpn.conf"

	run ./wg-vpn down
	[ "$status" -eq 0 ]
	assert_log "sudo ufw default allow outgoing"

	# ...or the WireGuard config has no Endpoint
	: >"$MOCK_LOG"
	printf 'WG_CONFIG_DIR="%s"\nWG_CONFIG_FILE="test-vpn.conf"\n' "$BATS_TEST_TMPDIR" >"$XDG_CONFIG_HOME/wg-vpn/wg-vpn.conf"
	sed -i '/^Endpoint/d' "$BATS_TEST_TMPDIR/test-vpn.conf"

	run ./wg-vpn down
	[ "$status" -eq 0 ]
	assert_log "sudo ufw default allow outgoing"
}

@test "wg-vpn version works from a checkout" {
	run ./wg-vpn version
	[ "$status" -eq 0 ]
	[ "$output" = "wg-vpn $(tr -d '[:space:]' <VERSION)" ]
}

@test "wg-vpn status never runs what the state file says" {
	cat >"$XDG_STATE_HOME/wg-vpn/wg-vpn.state" <<STATE
ENDPOINT_IP="198.51.100.1"
ENDPOINT_PORT="51820"
CONNECTION_NAME="test-vpn"
PREV_UFW_POLICY="allow"
WG_IFACE="\$(touch "$BATS_TEST_TMPDIR/ran")"
STATE

	run ./wg-vpn status
	[ "$status" -eq 0 ]
	[ ! -e "$BATS_TEST_TMPDIR/ran" ]
	[[ "$output" == *"Endpoint    : 198.51.100.1:51820"* ]]
	[[ "$output" == *"ignoring WG_IFACE"* ]]
}

@test "wg-vpn down passes only checked state values to ufw and nmcli" {
	: >"$MOCK_LOG"
	nm_profile test-vpn active
	cat >"$XDG_STATE_HOME/wg-vpn/wg-vpn.state" <<STATE
ENDPOINT_IP="--dry-run"
ENDPOINT_PORT="51820"
CONNECTION_NAME="test-vpn"
WG_IFACE="-x"
PREV_UFW_POLICY="allow --force"
ALLOWED_SUBNET="--version"
ALLOWED_SUBNET="192.168.1.0/24"
LD_PRELOAD="/tmp/evil.so"
STATE

	run ./wg-vpn down
	[ "$status" -eq 0 ]
	[[ "$output" == *"ignoring 'LD_PRELOAD'"* ]]
	assert_not_log "--dry-run"
	assert_not_log "--force"
	assert_not_log "--version"
	assert_not_log "out on -x"
	# what's valid is still cleaned up, and the policy falls back to allow
	assert_log "sudo ufw default allow outgoing"
	assert_log "sudo ufw delete allow out to 192.168.1.0/24"
	assert_log "nmcli connection down test-vpn"
	assert_not_active test-vpn
}

# 0.2.0 shipped with down leaving the VPN up: it disconnected only a profile
# marked as its own, and the mark was a property NetworkManager doesn't have.
@test "wg-vpn down brings the VPN down even when up didn't import its profile" {
	: >"$MOCK_LOG"
	# Already there before up: one you made yourself, or one an older wg-vpn left
	nm_profile test-vpn active
	cat >"$XDG_STATE_HOME/wg-vpn/wg-vpn.state" <<EOF
ENDPOINT_IP="198.51.100.1"
ENDPOINT_PORT="51820"
CONNECTION_NAME="test-vpn"
PREV_UFW_POLICY="allow"
WG_IFACE="wg0"
EOF

	run ./wg-vpn down
	[ "$status" -eq 0 ]
	assert_not_active test-vpn
	assert_profile test-vpn # disconnected, and kept
	assert_not_log "nmcli connection delete"
}

@test "wg-vpn up then down leaves nothing behind in NetworkManager" {
	: >"$MOCK_LOG"
	run ./wg-vpn up
	[ "$status" -eq 0 ] || {
		echo "up: $output" >&3
		return 1
	}
	assert_active test-vpn
	grep -qx 'CONNECTION_IMPORTED="1"' "$XDG_STATE_HOME/wg-vpn/wg-vpn.state"
	# The tunnel is the only DNS route. (This config has no IPv6, where
	# NetworkManager refuses an IPv6 search domain.)
	assert_log "ipv4.dns-search ~."
	assert_not_log "ipv6.dns-search"

	run ./wg-vpn down
	[ "$status" -eq 0 ]
	assert_not_active test-vpn
	assert_no_profile test-vpn
}

@test "wg-vpn up routes DNS over IPv6 too, when the tunnel has IPv6" {
	: >"$MOCK_LOG"
	sed -i 's#^Address = .*#Address = 10.0.0.2/32, fd00::2/128#' "$BATS_TEST_TMPDIR/test-vpn.conf"
	run ./wg-vpn up
	[ "$status" -eq 0 ]
	assert_log "ipv6.dns-search ~."
}

@test "wg-vpn up leaves a profile it didn't import as it found it" {
	: >"$MOCK_LOG"
	nm_profile test-vpn
	run ./wg-vpn up
	[ "$status" -eq 0 ]
	assert_not_log "nmcli connection import"
	assert_not_log "nmcli connection modify"
	run ! grep -qx 'CONNECTION_IMPORTED="1"' "$XDG_STATE_HOME/wg-vpn/wg-vpn.state"
}

@test "wg-vpn up stops on a subnets.list entry that isn't a subnet, before arming" {
	: >"$MOCK_LOG"
	printf '%s\n' "10.0.0.0/8" "--reset" >"$XDG_CONFIG_HOME/wg-vpn/subnets.list"

	run ./wg-vpn up
	[ "$status" -eq 1 ]
	[[ "$output" == *"'--reset' in "*"is not an address or CIDR subnet"* ]]
	assert_not_log "sudo ufw default deny outgoing"
	assert_not_log "sudo ufw allow out"
}
