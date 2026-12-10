# shellcheck shell=bash

SVC_ENTRIES="clients"
SVC_ACTIONS="status start stop restart config export rotate add remove"

VPN_MODULES_DIR="$(dirname "${BASH_SOURCE[0]}")/vpn"
VPN_PROTOCOLS=""
for _vpn_module in "$VPN_MODULES_DIR"/*.sh; do
	# shellcheck disable=SC1090
	. "$_vpn_module"
	_vpn_proto="$(basename "$_vpn_module" .sh)"
	VPN_PROTOCOLS="${VPN_PROTOCOLS:+$VPN_PROTOCOLS }$_vpn_proto"
done
unset _vpn_module _vpn_proto

_vpn_known() {
	case " $VPN_PROTOCOLS " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

_vpn_call() {
	local proto="$1" action="$2"
	shift 2
	"vpn_${proto}_${action}" "$@"
}

_vpn_check_protocol() {
	case "$1" in
	-*) usage_error "unknown option '$1'" "$2" ;;
	esac
	_vpn_known "$1" || usage_error "unknown protocol '$1', one of: $VPN_PROTOCOLS" "$2"
}

# An action that takes one protocol, or none: <action> "$@".
_vpn_one_protocol() {
	local sig="sdx vpn $1 [<protocol>]"
	shift
	[ $# -eq 0 ] || _vpn_check_protocol "$1" "$sig"
	[ $# -le 1 ] || usage_error "unexpected argument '$2'" "$sig"
}

_vpn_configured() {
	local p
	for p in $VPN_PROTOCOLS; do
		"vpn_${p}_configured" && echo "$p"
	done
	return 0
}

_vpn_port_specs() {
	local p
	for p in $(_vpn_configured); do
		"vpn_${p}_port"
	done
}

_vpn_targets() {
	if [ $# -gt 0 ]; then
		"vpn_${1}_configured" || die_hint "$1 is not configured" "sdx vpn add $1 <name>"
		echo "$1"
		return
	fi
	_vpn_configured
}

_vpn_retire_legacy() {
	local p
	if [ -f /etc/systemd/system/seedex-vpn.service ]; then
		systemctl is-active --quiet seedex-vpn 2>/dev/null && VPN_LEGACY_RUNNING=1
		systemctl disable --now seedex-vpn >/dev/null 2>&1 || true
		rm -f /etc/systemd/system/seedex-vpn.service
		systemctl daemon-reload
		echo "  retired the pre-module seedex-vpn unit"
	fi
	for p in $VPN_PROTOCOLS; do
		declare -F "vpn_${p}_migrate" >/dev/null || continue
		"vpn_${p}_migrate"
	done
}

_uplink_ra_key() {
	local dev
	dev=$(ip -4 route show default 2>/dev/null | awk '!dev { for (i = 1; i < NF; i++) if ($i == "dev") { dev = $(i + 1); print dev; break } }')
	[ -n "$dev" ] || return 0
	dev=$(printf '%s' "$dev" | tr '.' '/')
	[ "$(sysctl -n "net.ipv6.conf.$dev.accept_ra" 2>/dev/null)" = 1 ] || return 0
	echo "net.ipv6.conf.$dev.accept_ra=2"
}

vpn_forwarding_enable() {
	local entry changed=0
	for entry in net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 $(_uplink_ra_key); do
		grep -q "^${entry}\$" /etc/sysctl.conf 2>/dev/null && continue
		echo "$entry" >>/etc/sysctl.conf
		changed=1
	done
	[ "$changed" = 1 ] || [ "$(sysctl -n net.ipv4.ip_forward)" != 1 ] || return 1
	sysctl -p >/dev/null
}

vpn_host_provision() {
	need_root
	vpn_forwarding_enable || true
	firewall_apply
}

svc_provision() {
	need_root
	local p
	_vpn_retire_legacy
	echo "[1/3] Checking packages..."
	for p in $VPN_PROTOCOLS; do
		echo "  $p:"
		"vpn_${p}_packages"
	done

	echo "[2/3] Enabling IP forwarding..."
	if vpn_forwarding_enable; then
		echo "  Enabled"
	else
		echo "  Already enabled"
	fi

	echo "[3/3] Configuring firewall..."
	firewall_apply
	echo "  Enabled"

	echo "Configured protocols:"
	local n=0
	for p in $(_vpn_configured); do
		"vpn_${p}_provision"
		echo "  $p"
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || echo "  none"
}

svc_upgrade() {
	local p
	_vpn_retire_legacy
	# Only what the server runs: an update must not pull in the packages of
	# a protocol nobody configured, nor fail on them.
	for p in $(_vpn_configured); do
		"vpn_${p}_packages"
		"vpn_${p}_upgrade"
		[ "${VPN_LEGACY_RUNNING:-0}" = 0 ] || "vpn_${p}_active" || "vpn_${p}_start"
	done
}

svc_units() {
	local p
	for p in $(_vpn_configured); do
		echo "$("vpn_${p}_unit") vpn_$p"
	done
}

svc_start() {
	local p targets
	_vpn_one_protocol start "$@"
	need_root
	targets=$(_vpn_targets "$@") || exit $?
	for p in $targets; do
		"vpn_${p}_start"
	done
	[ -n "$targets" ] || echo "vpn: not configured"
}

svc_stop() {
	local p targets
	_vpn_one_protocol stop "$@"
	need_root
	targets=$(_vpn_targets "$@") || exit $?
	for p in $targets; do
		"vpn_${p}_stop"
	done
	[ -n "$targets" ] || echo "vpn: not configured"
}

svc_restart() {
	local p targets
	_vpn_one_protocol restart "$@"
	need_root
	targets=$(_vpn_targets "$@") || exit $?
	for p in $targets; do
		"vpn_${p}_restart"
	done
	[ -n "$targets" ] || echo "vpn: not configured"
}

svc_status() {
	local p up=0 n=0
	for p in $(_vpn_configured); do
		"vpn_${p}_active" && up=1
		n=$((n + 1))
	done
	status_header "VPN" "$up"
	if [ "$n" -eq 0 ]; then
		field "Protocols:" "none"
		return
	fi
	echo "  Protocols:"
	for p in $(_vpn_configured); do
		"vpn_${p}_status"
	done
}

svc_config() {
	local p targets
	_vpn_one_protocol config "$@"
	targets=$(_vpn_targets "$@") || exit $?
	section "Server:"
	printf '  %s\n' "$(get_ip || echo unknown)"
	for p in $targets; do
		"vpn_${p}_config"
	done
	[ -n "$targets" ] || echo "no vpn protocols"
}

svc_add() {
	local proto="${1:-}" sig="sdx vpn add <protocol> [<name>]"
	[ -n "$proto" ] || usage_error "missing protocol" "$sig"
	_vpn_check_protocol "$proto" "$sig"
	[ $# -lt 2 ] || wg_check_name "$2" "$sig"
	[ $# -le 2 ] || usage_error "unexpected argument '$3'" "$sig"
	need_root
	_vpn_call "$proto" add "${2:-}"
}

svc_remove() {
	local proto="${1:-}" sig="sdx vpn remove <protocol> {<name> … | --all [--yes]}" arg all=0 yes=0
	[ -n "$proto" ] || usage_error "missing protocol" "$sig"
	_vpn_check_protocol "$proto" "$sig"
	shift
	for arg in "$@"; do
		[ "$arg" != --all ] || all=1
	done
	if [ "$all" = 1 ]; then
		for arg in "$@"; do
			case "$arg" in
			--all) ;;
			--yes | -y) yes=1 ;;
			*) usage_error "unexpected argument '$arg'" "$sig" ;;
			esac
		done
	else
		[ $# -gt 0 ] || usage_error "missing client name" "$sig"
		for arg in "$@"; do
			wg_check_name "$arg" "$sig"
		done
	fi
	need_root
	"vpn_${proto}_configured" || die_hint "$proto is not configured" "sdx vpn add $proto <name>"
	[ "$all" = 1 ] || {
		_vpn_call "$proto" remove "$@"
		return
	}
	[ -n "$("vpn_${proto}_clients")" ] || {
		echo "no $proto clients"
		return
	}
	[ "$yes" = 1 ] || confirm "$sig" "revoke all $proto clients?"
	_vpn_call "$proto" remove --all
}

svc_export() {
	local proto="" dir="" p targets first=1
	local sig="sdx vpn export [<protocol> [<name> …]] [-o <dir> | --output <dir>]"
	local -a names=()
	while [ $# -gt 0 ]; do
		case "$1" in
		-o | --output)
			[ -n "${2:-}" ] || usage_error "missing directory" "$sig"
			dir="${2%/}"
			dir="${dir:-/}"
			shift
			;;
		-*) usage_error "unknown option '$1'" "$sig" ;;
		*)
			if [ -z "$proto" ]; then
				_vpn_check_protocol "$1" "$sig"
				proto="$1"
			else
				wg_check_name "$1" "$sig"
				names+=("$1")
			fi
			;;
		esac
		shift
	done
	targets=$(_vpn_targets ${proto:+"$proto"}) || exit $?
	for p in $targets; do
		# A protocol without clients has nothing to export, and failing on
		# it would hide the clients of the next one.
		[ -n "$proto" ] || [ -n "$("vpn_${p}_clients")" ] || continue
		[ "$first" = 1 ] || [ -n "$dir" ] || echo
		"vpn_${p}_export" "$dir" "${names[@]}"
		first=0
	done
	[ "$first" = 0 ] || die_hint "no clients" "sdx vpn add <protocol> <name>"
}

vpn_ip_sync() {
	local ip="$1" p n total=0
	for p in $(_vpn_configured); do
		n=$("vpn_${p}_ip_sync" "$ip")
		total=$((total + n))
	done
	echo "$total"
}

svc_rotate() {
	local p targets arg yes=0 sig="sdx vpn rotate [--yes] [<protocol>]"
	local -a protocols=()
	for arg in "$@"; do
		case "$arg" in
		--yes | -y) yes=1 ;;
		*)
			_vpn_check_protocol "$arg" "$sig"
			[ "${#protocols[@]}" -eq 0 ] || usage_error "unexpected argument '$arg'" "$sig"
			protocols+=("$arg")
			;;
		esac
	done
	need_root
	targets=$(_vpn_targets "${protocols[@]}") || exit $?
	[ -n "$targets" ] || {
		echo "no configured vpn protocols"
		return
	}
	for p in $targets; do
		"vpn_${p}_rotate_check"
	done
	[ "$yes" = 1 ] ||
		confirm "$sig" "rotate VPN credentials for ${targets//$'\n'/, }? Existing clients stop working."
	for p in $targets; do
		"vpn_${p}_rotate"
	done
}

svc_help() {
	cat <<EOF
start [<protocol>]	Start every configured protocol, or one
stop [<protocol>]	Stop every configured protocol, or one
restart [<protocol>]	Restart every configured protocol, or one
config [<protocol>]	Show the server address, ports, public keys and clients
add <protocol> [<name>]	Add a client; protocols: $VPN_PROTOCOLS
remove <protocol> {<name> … | --all [--yes]}	Revoke clients
export [<protocol> [<name> …]] [-o <dir> | --output <dir>]	Print client configs, or write them to a directory
rotate [--yes] [<protocol>]	Issue new keys and parameters, revoking every client
EOF
}

svc_dispatch() {
	local action="$1"
	shift

	case "$action" in
	status)
		no_args "sdx vpn status" "$@"
		svc_status
		;;
	start | stop | restart | config | add | remove | export | rotate) "svc_$action" "$@" ;;
	*) return 127 ;;
	esac
}
