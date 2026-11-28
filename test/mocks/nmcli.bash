#!/usr/bin/env bash
# nmcli for the unit tests: a NetworkManager small enough to reason about,
# that answers the calls wg-vpn makes the way the real one does.
#
# It keeps its profiles in $MOCK_NM_DIR, knows which are up, and refuses a
# property or field it doesn't know, the way nmcli refuses one NetworkManager
# doesn't have. wg-vpn 0.2.0 shipped depending on one (connection.description)
# because the mock it was tested with answered anything. Add a name below only
# once test/integration/networkmanager.bats shows the real nmcli accepts it.
#
#   MOCK_NMCLI_UP_EXIT   exit status of `connection up` (default 0)
#   MOCK_NMCLI_DEVICE    the interface a connection gets (default wg0)
set -u
echo "nmcli $*" >>"${MOCK_LOG:?}"
dir=${MOCK_NM_DIR:?}
mkdir -p "$dir/profiles" "$dir/active"

properties=" ipv4.dns-priority ipv4.dns-search ipv6.dns-priority ipv6.dns-search connection.autoconnect "
fields=" GENERAL.DEVICES GENERAL.STATE IP4.ADDRESS IP6.ADDRESS ipv6.method "

mode="" want=""
if [[ "${1:-}" == -g || "${1:-}" == -f ]]; then
    mode=$1 want=$2
    shift 2
fi
[[ "${1:-}" == connection ]] || exit 0
verb=${2:-}
shift 2

no_such() {
    echo "Error: $1 - no such connection profile." >&2
    exit 10
}

case "$verb" in
import) # import type wireguard file <path>
    name=$(basename "$4" .conf)
    method=disabled # NetworkManager's import: IPv6 only if the config has an IPv6 address
    grep -qiE '^[[:space:]]*Address[[:space:]]*=.*:' "$4" && method=manual
    echo "$method" >"$dir/profiles/$name"
    echo "Connection '$name' (00000000-0000-4000-8000-000000000000) successfully added."
    ;;
show)
    name=$1
    [[ -f "$dir/profiles/$name" ]] || no_such "$name"
    [[ -n "$want" ]] || exit 0
    IFS=, read -ra asked <<<"$want"
    for field in "${asked[@]}"; do
        [[ "$fields" == *" $field "* ]] || {
            echo "Error: 'connection show': invalid field '$field'" >&2
            exit 2
        }
    done
    for field in "${asked[@]}"; do
        value=""
        case "$field" in
        GENERAL.DEVICES) [[ -f "$dir/active/$name" ]] && value=${MOCK_NMCLI_DEVICE:-wg0} ;;
        GENERAL.STATE) [[ -f "$dir/active/$name" ]] && value=activated ;;
        ipv6.method) value=$(cat "$dir/profiles/$name") ;;
        esac
        if [[ "$mode" == -g ]]; then
            echo "$value"
        else
            printf '%-40s%s\n' "$field:" "${value:---}"
        fi
    done
    ;;
modify) # modify <name> <property> <value> [<property> <value>]...
    name=$1
    shift
    [[ -f "$dir/profiles/$name" ]] || no_such "$name"
    while (($# >= 2)); do
        [[ "$properties" == *" $1 "* ]] || {
            echo "Error: invalid property '${1#*.}': '${1#*.}' not among the properties of '${1%%.*}'." >&2
            exit 2
        }
        if [[ "$1" == ipv6.dns-search && "$(cat "$dir/profiles/$name")" == disabled ]]; then
            echo "Error: Failed to modify connection '$name': ipv6.dns-search: this property is not allowed for 'method=disabled'" >&2
            exit 1
        fi
        shift 2
    done
    ;;
up)
    [[ -f "$dir/profiles/$1" ]] || no_such "$1"
    if [[ "${MOCK_NMCLI_UP_EXIT:-0}" -ne 0 ]]; then
        echo "Error: Connection activation failed: (mocked)" >&2
        exit "$MOCK_NMCLI_UP_EXIT"
    fi
    touch "$dir/active/$1"
    echo "Connection successfully activated"
    ;;
down)
    [[ -f "$dir/active/$1" ]] || {
        echo "Error: '$1' is not an active connection." >&2
        exit 10
    }
    rm -f "$dir/active/$1"
    echo "Connection '$1' successfully deactivated"
    ;;
delete)
    [[ -f "$dir/profiles/$1" ]] || no_such "$1"
    rm -f "$dir/profiles/$1" "$dir/active/$1"
    echo "Connection '$1' (00000000-0000-4000-8000-000000000000) successfully deleted."
    ;;
esac
exit 0
