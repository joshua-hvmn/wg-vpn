if [[ "$ENTRYPOINT_LOADED" != "true" ]]; then
    echo "Error: This script is a component of wg-vpn and cannot be run directly."
    echo "Run 'wg-vpn [cmd]'"
    exit 1
fi

# Helpers
die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}
error() {
    printf 'error: %s\n' "$*" >&2
}
warn() {
    printf 'warning: %s\n' "$*" >&2
}
info() {
    printf '→ %s\n' "$*"
}

## What a file says is data: every value is checked before it reaches ufw or
#  nmcli as an argument, so none can be read as an option, and nothing in a
#  file is ever run.
valid_address() { # an IPv4 or IPv6 address
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && return 0
    [[ "$1" == *:* && "$1" =~ ^[0-9A-Fa-f:.]+$ ]]
}
valid_subnet() { # an address, or address/prefix
    [[ "$1" != */* ]] || [[ "${1#*/}" =~ ^[0-9]{1,3}$ ]] || return 1
    valid_address "${1%%/*}"
}
valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]]
}
valid_iface() { # a Linux interface name
    [[ "$1" != -* && "$1" =~ ^[A-Za-z0-9_.-]{1,15}$ ]]
}
valid_connection() { # an nmcli connection name
    [[ -n "$1" && "$1" != -* && "$1" != *[[:cntrl:]]* ]]
}

## Acquire lock on state
#  USAGE: acquire_lock [shared|exclusive]
#  - shared: for read-only ops (status), multiple readers but blocked if writer lock
#  - exclusive: state mutation (VPN up/down, rule changes)
#  Safe to call more than once in one process
acquire_lock() {
    local mode="${1:-exclusive}"

    if [[ "$LOCK_ACQUIRED" -eq 1 ]]; then
        [[ "$LOCK_MODE" == "$mode" ]] && return 0
        [[ "$LOCK_MODE" == "exclusive" && "$mode" == "shared" ]] && return 0
    else
        mkdir -p "$STATE_DIR"
        exec {LOCK_FD}>"$LOCK_FILE"
    fi

    local flag="-x"
    [[ "$mode" == "shared" ]] && flag="-s"

    flock -w 5 "$flag" "$LOCK_FD" || die "Another instance of wg-vpn is currently running. Please wait."
    LOCK_ACQUIRED=1
    LOCK_MODE="$mode"
}

_cleanup_vpn() {
    local from_trap="${1:-0}"
    [ "$from_trap" -eq 1 ] && error "VPN startup failed, or the script was otherwise interrupted. Rolling back..."

    # 1. Restore UFW default outgoing policy
    if [[ -n "${PREV_UFW_POLICY:-}" ]]; then
        sudo ufw default "$PREV_UFW_POLICY" outgoing >/dev/null 2>&1 || true
    else
        sudo ufw default allow outgoing >/dev/null 2>&1 || true
    fi

    # 2. Delete endpoint rule
    if [[ -n "${ENDPOINT_IP:-}" && -n "${ENDPOINT_PORT:-}" ]]; then
        sudo ufw delete allow out to "$ENDPOINT_IP" port "$ENDPOINT_PORT" proto udp >/dev/null 2>&1 || true
    fi

    # 3. Delete interface rule
    if [[ -n "${WG_IFACE:-}" ]]; then
        sudo ufw delete allow out on "$WG_IFACE" >/dev/null 2>&1 || true
    fi

    # 4. Delete allowed subnets
    if [[ "${#ALLOWED_SUBNETS[@]}" -eq 0 ]]; then
        if [[ -f "${STATE_FILE:-}" ]]; then
            get_list_from_map_file "ALLOWED_SUBNET" "$STATE_FILE" "ALLOWED_SUBNETS" || true
        fi
        if [[ "${#ALLOWED_SUBNETS[@]}" -eq 0 && -f "${SUBNETS_FILE:-}" ]]; then
            get_list_from_list_file "$SUBNETS_FILE" "ALLOWED_SUBNETS" || true
        fi
    fi
    if [[ "${#ALLOWED_SUBNETS[@]}" -gt 0 ]]; then
        for subnet in "${ALLOWED_SUBNETS[@]}"; do
            valid_subnet "$subnet" || {
                warn "ignoring '$subnet': not an address or CIDR subnet"
                continue
            }
            sudo ufw delete allow out to "$subnet" >/dev/null 2>&1 || true
        done
    fi

    # 5. Bring the connection down, and delete its profile if up imported it.
    #    One that was already there (yours, or left by an older wg-vpn) is kept.
    if [[ -n "${CONNECTION_NAME:-}" ]]; then
        info "Bringing connection down: $CONNECTION_NAME"
        nmcli connection down "$CONNECTION_NAME" >/dev/null 2>&1 || true
        if [[ "${CONNECTION_IMPORTED:-0}" == 1 ]]; then
            info "Removing connection profile: $CONNECTION_NAME"
            nmcli connection delete "$CONNECTION_NAME" >/dev/null 2>&1 || true
        fi
    fi

    sudo ufw reload >/dev/null 2>&1 || true

    if [[ -f "${STATE_FILE:-}" ]]; then
        rm -f "$STATE_FILE"
    fi
}

rollback_on_error() {
    trap - EXIT
    _cleanup_vpn 1
    info "Rollback complete. Network restored to previous state."
}

## Get indexed array from map file
# USAGE: get_list_from_map_file <KEY> <FILE> <TARGET_ARRAY_NAME>
# - Gather all values for given a key in a given map file into a global array
get_list_from_map_file() {
    local key="$1"
    local file="$2"
    local target_name="$3"

    declare -g -a "$target_name"
    local -n _map_target_ref="$target_name"
    _map_target_ref=()

    [[ -f "$file" ]] || return 1

    local k v
    while IFS='=' read -r k v || [[ -n "$k" ]]; do
        # Strip key whitespaces
        k="${k// /}"

        # Skip comments, empty lines, non-matches
        [[ -z "$k" || "$k" == \#* || "$k" != "$key" ]] && continue

        # Strip quotes
        v="${v#\"}"
        v="${v%\"}"
        v="${v#\'}"
        v="${v%\'}"

        # Strip value whitespaces
        v="${v#"${v%%[![:space:]]*}"}"
        v="${v%"${v##*[![:space:]]}"}"

        [[ -n "$v" ]] && _map_target_ref+=("$v")
    done <"$file"
}

## Get Indexed Array from list file
#  USAGE: get_list_from_list_file <FILE> <TARGET_ARRAY_NAME>
#  - Use this function to build a list from a list file
#  - Clears and overwrites the global array that is targeted
#  - Strips comments and whitespaces
get_list_from_list_file() {
    local file="$1"
    local target_name="$2"

    declare -g -a "$target_name"
    local -n _list_target_ref="$target_name"
    _list_target_ref=()

    [[ -f "$file" ]] || return 1

    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}" # Strip comments
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" ]] && _list_target_ref+=("$line")
    done <"$file"
}

## [Y/n]
#  USAGE: yes_no [prompt message] [default answer]
#  Pass y or n after the message argument to change the default enter option and the displayed
#  answer in the non-interactive output
yes_no() {
    local msg="${1:-''}"
    local default="${2:-y}"
    local silent_return_val prompt

    case "$default" in
    n | N | [nN]o | [nN]O | [nN][oO])
        prompt="[y/N]"
        silent_return_val=1
        ;;
    [yY] | [yY]es | [yY][eE][sS])
        prompt="[Y/n]"
        silent_return_val=0
        ;;
    *)
        die "internal error: incorrect usage: 'yes_no \"$msg\" \"$default\"'"
        ;;
    esac

    if [[ "$NONINTERACTIVE" -eq 1 ]]; then
        info "(non-interactive) $msg $prompt: $default"
        return "$silent_return_val"
    fi

    local response
    while true; do
        read -r -p "$msg $prompt: " response || return 1
        [[ -z "$response" ]] && response="$default"
        case "$response" in
        n | N | [nN]o | [nN]O | [nN][oO])
            return 1
            ;;
        [yY] | [yY]es | [yY][eE][sS])
            return 0
            ;;
        *)
            info "Invalid response: $response"
            ;;
        esac
    done
}

## Get environment variable value from file
#  - USAGE: 'get_env_var <KEY> <FILE>'
#  Checks current shell for the variable, then searches the file
#  Returns the value or 'error'
get_env_var() {
    local key="$1"
    local file="$2"
    local default="${3:-}"

    # Prefer already-exported value
    if [[ -n "${!key:-}" ]]; then
        printf '%s' "${!key}"
        return 0
    fi

    local file_val
    file_val=$(sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -1)
    file_val="${file_val%\"}" # Strip trailing quote
    file_val="${file_val#\"}" # Strip leading quote
    file_val="${file_val%\'}"
    file_val="${file_val#\'}"
    if [[ -n "$file_val" ]]; then
        printf '%s' "$file_val"
    else
        printf '%s' "$default"
    fi
}

make_temp() {
    [[ $# -eq 1 ]] || return 2
    local target="$1"
    local dir="${target%/*}"
    local base="${target##*/}"

    [[ -d "$dir" && -w "$dir" ]] || return 1

    local umask_old
    umask_old=$(umask)
    umask 077

    local tmp_file
    if command -v mktemp >/dev/null 2>&1; then
        tmp_file=$(mktemp "$dir/.$base.XXXXXX") || {
            umask "$umask_old"
            return 1
        }
    else
        # Bash fallback
        tmp_file="$dir/.$base.$$.$RANDOM"
        set -C
        : >"$tmp_file" 2>/dev/null || {
            umask "$umask_old"
            return 1
        }
        set +C
        chmod 600 "$tmp_file"
    fi

    umask "$umask_old"
    printf '%s\n' "$tmp_file"
}

edit_kv() {
    [[ $# -ge 2 ]] || return 2

    local rm_mode=0 key value target
    if [[ "$1" == "rm" ]]; then
        rm_mode=1
        key="$2"
        target="$3"
    else
        key="$1"
        value="$2"
        target="$3"
    fi

    [[ -n "$target" ]] || return 1
    local dir="${target%/*}"
    [[ -d "$dir" && -w "$dir" ]] || return 1
    [[ -f "$target" ]] || touch -- "$target" 2>/dev/null || return 1

    # Escape key for sed
    local ekey
    ekey=$(printf '%s' "$key" | sed 's/\\/\\\\/g; s/[][\/.^$*]/\\&/g')

    local tmp
    tmp=$(make_temp "$target") || return 1

    sed "/^${ekey}=/d" "$target" >"$tmp" || {
        rm -f -- "$tmp"
        return 1
    }

    if [[ "$rm_mode" -eq 0 ]]; then
        # check for newline
        [[ -s "$tmp" && "$(tail -c 1 "$tmp" 2>/dev/null)" != $'\n' ]] && printf '\n' >>"$tmp"
        printf '%s=%s\n' "$key" "$value" >>"$tmp" || {
            rm -f -- "$tmp"
            return 1
        }
    fi

    local perms
    perms=$(stat -c %a "$target" 2>/dev/null || printf '600')
    chmod "$perms" "$tmp"
    mv -f -- "$tmp" "$target" || {
        rm -f -- "$tmp"
        return 1
    }
}

## Original destination of every conntrack entry in one address family
conntrack_destinations() {
    local family="$1"
    shift
    sudo conntrack -L -f "$family" "$@" 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^dst=/) { print substr($i, 5); break } }' ||
        true
}

## Delete every entry in a family whose destination the kill-switch rejects
flush_family() {
    local family="$1"
    shift

    local all
    all=$(conntrack_destinations "$family")
    [[ -n "$all" ]] || return 0

    local keep="" net
    for net in "$@"; do
        keep+="$(conntrack_destinations "$family" -d "$net")"$'\n'
    done

    local dst
    while read -r dst; do
        [[ -n "$dst" ]] || continue
        sudo conntrack -D -f "$family" -d "$dst" >/dev/null 2>&1 || true
    done < <(comm -23 <(printf '%s\n' "$all" | sort -u) <(printf '%s\n' "$keep" | sort -u))
}

## Flush established flows
#  ufw accepts RELATED,ESTABLISHED on output before any user rule, so connections opened before
#  the kill-switch armed will use the old routes until their conntrack entries are gone
#
#  Only the entries the new rules would reject are deleted, rather than using 'conntrack -F',
#  which would kill an inbound SSH connection controlling the environment.
flush_established_flows() {
    if ! command -v conntrack >/dev/null 2>&1; then
        warn "conntrack not found. Connections opened before now may keep"
        info "using the previous route. Install conntrack-tools to close this gap."
        return 0
    fi

    local -a preserve=()
    if [[ -n "${ENDPOINT_IP:-}" ]]; then
        preserve+=("$ENDPOINT_IP")
    fi
    if [[ "${#ALLOWED_SUBNETS[@]}" -gt 0 ]]; then
        preserve+=("${ALLOWED_SUBNETS[@]}")
    fi

    # Preserves any inbound connection (security trade-off is in SECURITY.md)
    local addr
    while read -r addr; do
        [[ -n "$addr" ]] && preserve+=("$addr")
    done < <(ip -o addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1]}')

    local family
    for family in ipv4 ipv6; do
        flush_family "$family" "${preserve[@]}"
    done
}

ensure_subnets_file() {
    [[ -f "$SUBNETS_FILE" ]] && return 0
    info "Generating default private subnets list..."
    mkdir -p "$CONFIG_DIR"
    cat >"$SUBNETS_FILE" <<'EOF'
# Local network subnets to bypass the VPN kill-switch
# These are standard CIDR local ranges (IPv4 and IPv6).
# Add or remove allowed IPs below as needed. One per line.
10.0.0.0/8
172.16.0.0/12
192.168.0.0/16
fc00::/7
EOF
}

## load required files
load_config() {
    init_config
    ensure_subnets_file

    [[ -f "$CONFIG_FILE" ]] || die "missing $CONFIG_FILE"
    for var_name in "${!ENV_VARS[@]}"; do
        local val
        val=$(get_env_var "$var_name" "$CONFIG_FILE")
        declare -g -x "$var_name=$val"
    done

    [[ -n "${WG_CONFIG_DIR:-}" ]] || die "WG_CONFIG_DIR not set in $CONFIG_FILE"
    [[ -n "${WG_CONFIG_FILE:-}" ]] || die "WG_CONFIG_FILE not set in $CONFIG_FILE"

    CONFIG_PATH="${WG_CONFIG_DIR%/}/${WG_CONFIG_FILE}"

    # Connection name = filename without .conf (nmcli default behaviour)
    CONNECTION_NAME="${WG_CONFIG_FILE%.conf}"
    valid_connection "$CONNECTION_NAME" ||
        die "WG_CONFIG_FILE '$WG_CONFIG_FILE' in $CONFIG_FILE can't name a connection (it starts with '-')."
    export CONFIG_PATH CONNECTION_NAME
}

# 'up' needs an additional check, but it would kill teardown
load_env() {
    load_config
    [[ -f "$CONFIG_PATH" ]] || die "config file not found: $CONFIG_PATH"
}

load_state_file() {
    [[ -f "$STATE_FILE" ]] || die "State file missing ($STATE_FILE)."

    # Only the keys wg-vpn writes, and only values of the shape it writes:
    # they become arguments to sudo ufw and nmcli
    local key val ok
    while IFS='=' read -r key val || [[ -n "$key" ]]; do
        # strip whitespaces from key
        key="${key// /}"

        [[ -z "$key" || "$key" == \#* ]] && continue

        val="${val#\"}"
        val="${val%\"}"
        val="${val#\'}"
        val="${val%\'}"

        ok=1
        case "$key" in
        ENDPOINT_IP) valid_address "$val" || ok=0 ;;
        ENDPOINT_PORT) valid_port "$val" || ok=0 ;;
        CONNECTION_NAME) valid_connection "$val" || ok=0 ;;
        CONNECTION_IMPORTED) [[ "$val" == 0 || "$val" == 1 ]] || ok=0 ;;
        WG_IFACE) valid_iface "$val" || ok=0 ;;
        PREV_UFW_POLICY) [[ "$val" == allow || "$val" == deny || "$val" == reject ]] || ok=0 ;;
        ALLOWED_SUBNET) continue ;; # a list: get_list_from_map_file reads it
        PREV_IPV6_STATE)
            # wg-vpn 0.1.x switched IPv6 off with sysctl; 0.2 leaves it to ufw
            [[ "$val" == 0 ]] && warn "this session was started by wg-vpn 0.1.x, which switched IPv6 off. Switch it back on: sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0"
            continue
            ;;
        *)
            warn "ignoring '$key' in $STATE_FILE: not a key wg-vpn writes"
            continue
            ;;
        esac
        if [[ "$ok" -eq 0 ]]; then
            warn "ignoring $key in $STATE_FILE: '$val' is not a value wg-vpn writes"
            continue
        fi

        declare -g -x "$key=$val"
    done <"$STATE_FILE"
}

parse_endpoint() {
    local line
    line=$(grep -E '^\s*Endpoint\s*=' "$CONFIG_PATH" | head -1) ||
        die "no Endpoint= line found in $CONFIG_PATH"

    # Strip inline comments
    line="${line%%#*}"
    # Strip key and leading/trailing whitespace
    line="${line#*=}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    if [[ "$line" == \[*\]:* ]]; then
        # IPv6
        ENDPOINT_IP="${line#\[}"
        ENDPOINT_IP="${ENDPOINT_IP%%\]*}"
        ENDPOINT_PORT="${line##*\]:}"
    else
        # IPv4
        ENDPOINT_IP="${line%:*}"
        ENDPOINT_PORT="${line##*:}"
    fi

    ENDPOINT_IP="${ENDPOINT_IP#"${ENDPOINT_IP%%[![:space:]]*}"}"
    ENDPOINT_IP="${ENDPOINT_IP%"${ENDPOINT_IP##*[![:space:]]}"}"
    ENDPOINT_PORT="${ENDPOINT_PORT#"${ENDPOINT_PORT%%[![:space:]]*}"}"
    ENDPOINT_PORT="${ENDPOINT_PORT%"${ENDPOINT_PORT##*[![:space:]]}"}"

    [[ -n "$ENDPOINT_IP" && -n "$ENDPOINT_PORT" && "$ENDPOINT_PORT" =~ ^[0-9]+$ ]] ||
        die "failed to parse Endpoint from $CONFIG_PATH (got ip='$ENDPOINT_IP' port='$ENDPOINT_PORT')"

    export ENDPOINT_IP ENDPOINT_PORT
}

## ufw rules take addresses, not names ("Bad destination address"), and a name
#  couldn't be looked up again once outgoing traffic is denied
require_numeric_endpoint() {
    valid_address "$ENDPOINT_IP" && return 0
    die "Endpoint '$ENDPOINT_IP' in $CONFIG_PATH is a hostname, and wg-vpn needs an address. Look it up (getent ahosts $ENDPOINT_IP) and put the address in the config."
}

check_deps() {
    for dep in "${DEPENDENCIES[@]}"; do
        command -v "$dep" >/dev/null 2>&1 || die "Missing dependency: $dep"
    done
}

capture_pre_vpn_state() {
    info "Gathering pre-VPN state data..."

    local raw
    raw=$(LANG=C sudo ufw status verbose | grep -o '[a-z]* (outgoing)' | awk '{print $1}' || true)

    case "$raw" in
    allow | deny | reject)
        PREV_UFW_POLICY="$raw"
        ;;
    *)
        warn "could not reliably determine the current UFW outgoing policy (got: '${raw:-<empty>}')."
        info "Defaulting to 'allow' on teardown. If your previous policy was 'deny' or 'reject', re-apply it manually: sudo ufw default <policy> outgoing"
        PREV_UFW_POLICY="allow"
        ;;
    esac
    export PREV_UFW_POLICY
}

write_initial_state() {
    mkdir -p "${STATE_FILE%/*}"
    local tmp
    tmp=$(make_temp "$STATE_FILE") || die "cannot create temp state file"

    {
        cat <<EOF
ENDPOINT_IP="$ENDPOINT_IP"
ENDPOINT_PORT="$ENDPOINT_PORT"
CONNECTION_NAME="$CONNECTION_NAME"
CONNECTION_IMPORTED="${CONNECTION_IMPORTED:-0}"
PREV_UFW_POLICY="$PREV_UFW_POLICY"
EOF
        for subnet in "${ALLOWED_SUBNETS[@]}"; do
            printf 'ALLOWED_SUBNET="%s"\n' "$subnet"
        done
    } >"$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$STATE_FILE"
}

update_state_interface() {
    info "Gathering active interface data..."
    local tries=0
    while [[ $tries -lt 15 ]]; do
        WG_IFACE=$(nmcli -g GENERAL.DEVICES connection show "$CONNECTION_NAME" 2>/dev/null | head -n1 || true)
        [[ -n "$WG_IFACE" ]] && break
        sleep 0.3
        ((tries++)) || true
    done
    [[ -n "$WG_IFACE" ]] || die "could not determine interface for $CONNECTION_NAME"

    local tmp
    tmp=$(make_temp "$STATE_FILE") || die "cannot create temp state file"
    cp -- "$STATE_FILE" "$tmp"
    printf 'WG_IFACE="%s"\n' "$WG_IFACE" >>"$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$STATE_FILE"

    export WG_IFACE
}

## Ensure UFW is active, not just installed
check_ufw_active() {
    local ufw_status
    ufw_status=$(sudo ufw status 2>/dev/null | head -1)

    if [[ "$ufw_status" != "Status: active" ]]; then
        warn "security: UFW is installed but not active."
        info "wg-vpn's kill-switch relies entirely on UFW enforcing its rules;"
        info "with UFW inactive, no traffic will actually be blocked."
        if [[ "${NONINTERACTIVE:-0}" -eq 1 ]]; then
            die "UFW is not active. Enable it manually or run interactively. Aborting."
        fi
        if yes_no "Would you like wg-vpn to enable UFW now?"; then
            sudo ufw --force enable >/dev/null 2>&1 || die "Failed to enable UFW."
            info "UFW enabled."
        else
            die "Cannot proceed safely without UFW active. Aborting."
        fi
    fi
}

check_ufw_ipv6() {
    local ufw_config="/etc/default/ufw"

    [[ -f "$ufw_config" ]] || return 0 # Skip for test environments

    if grep -q -i "^IPV6=no" "$ufw_config" || ! grep -q -i "^IPV6=yes" "$ufw_config"; then
        warn "security: UFW is not configured to manage IPv6."
        info "This is required to prevent data leaks when the VPN killswitch is active."
        if [[ "${NONINTERACTIVE:-0}" -eq 1 ]]; then
            die "UFW does not manage IPv6. Set IPV6=yes in $ufw_config, or run interactively. Aborting."
        fi

        if yes_no "Would you like wg-vpn to automatically enable UFW IPv6 support now?"; then
            sudo sed -i 's/^IPV6=no/IPV6=yes/i' "$ufw_config" || true

            if ! grep -q -i "^IPV6=yes" "$ufw_config"; then
                echo "IPV6=yes" | sudo tee -a "$ufw_config" >/dev/null
            fi

            sudo ufw reload >/dev/null 2>&1
            info "UFW IPv6 support enabled"
        else
            die "Cannot proceed safely without IPv6 support. Aborting."
        fi
    fi
}
