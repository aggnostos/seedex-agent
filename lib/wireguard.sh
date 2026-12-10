# shellcheck shell=bash

[ -n "${SEEDEX_WIREGUARD_SH:-}" ] && return 0
SEEDEX_WIREGUARD_SH=1

WG_ROOT="/etc/seedex/vpn"

wg_bind() {
	local proto="$1" action
	for action in unit port packages configured active provision genconfig add remove clients export ip_sync rotate rotate_check config status start stop restart upgrade; do
		eval "vpn_${proto}_${action}() { wg_${action} $proto \"\$@\"; }"
	done
}

wg_profile() {
	WG_PROTO="$1"
	"vpn_${WG_PROTO}_profile"
	WG_DIR="$WG_ROOT/$WG_PROTO"
	WG_CONFIG="$WG_CONF_DIR/$WG_IFACE.conf"
	WG_CLIENTS="$WG_DIR/clients"
	WG_NAME="seedex-vpn-$WG_PROTO"
	WG_SERVICE="$WG_QUICK@$WG_IFACE"
}

_wg_foreign() {
	[ -f "$WG_CONFIG" ] && [ ! -f "$WG_DIR/.server_pubkey" ]
}

_wg_hook() {
	local hook="vpn_${WG_PROTO}_$1"
	shift
	declare -F "$hook" >/dev/null || return 0
	"$hook" "$@"
}

_wg_load_params() {
	_wg_hook params_load
}

wg_port() {
	wg_profile "$1"
	printf '%s/udp:%s\n' "$WG_PORT" "$WG_TITLE"
}

wg_unit() {
	wg_profile "$1"
	echo "$WG_SERVICE"
}

wg_packages() {
	wg_profile "$1"
	_wg_hook install
}

wg_configured() {
	wg_profile "$1"
	[ -f "$WG_DIR/.server_pubkey" ] && { [ -f "$WG_CONFIG" ] || [ -f "$WG_DIR/$WG_IFACE.conf" ]; }
}

wg_active() {
	wg_profile "$1"
	systemctl is-active --quiet "$WG_SERVICE" 2>/dev/null
}

_wg_render_config() {
	local priv="$1"
	{
		echo "[Interface]"
		echo "Address = ${WG_NET}.1/24, ${WG_NET6}::1/64"
		echo "ListenPort = $WG_PORT"
		echo "PrivateKey = $priv"
		_wg_hook params_block
		echo "PostUp = iptables -t nat -A POSTROUTING -s ${WG_NET}.0/24 ! -o $WG_IFACE -j MASQUERADE; ip6tables -t nat -A POSTROUTING -s ${WG_NET6}::/64 ! -o $WG_IFACE -j MASQUERADE"
		echo "PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET}.0/24 ! -o $WG_IFACE -j MASQUERADE; ip6tables -t nat -D POSTROUTING -s ${WG_NET6}::/64 ! -o $WG_IFACE -j MASQUERADE"
	} >"$WG_CONFIG"
	chmod 600 "$WG_CONFIG"
}

wg_genconfig() {
	wg_profile "$1"
	need_root
	command -v "$WG_TOOL" >/dev/null 2>&1 || die_hint "$WG_TOOL not found" "install.sh vpn"
	! _wg_foreign || die_hint "$WG_CONFIG was not created by seedex" "move it away"
	[ ! -f "$WG_CONFIG" ] || return 0

	mkdir -p "$WG_DIR" "$WG_CONF_DIR"
	chmod 700 "$WG_DIR" "$WG_CONF_DIR"

	local priv pub
	priv=$("$WG_TOOL" genkey)
	pub=$(echo "$priv" | "$WG_TOOL" pubkey)
	_wg_hook params_gen
	_wg_load_params
	_wg_render_config "$priv"
	echo 0 >"$WG_DIR/.next_client"
	echo "$pub" >"$WG_DIR/.server_pubkey"
	echo "configured $WG_PROTO (port $WG_PORT/udp)"
}

# Puts the messages of wg-quick under the tag 'sdx vpn logs' reads.
_wg_journal() {
	local dir="/etc/systemd/system/$WG_SERVICE.service.d"
	mkdir -p "$dir"
	printf '[Service]\nSyslogIdentifier=seedex-vpn\n' >"$dir/50-seedex-journal.conf"
	systemctl daemon-reload
}

_wg_enable_service() {
	systemctl cat "$WG_QUICK@.service" >/dev/null 2>&1 ||
		die_hint "$WG_QUICK@.service not found" "install.sh vpn"
	_wg_journal
	systemctl enable "$WG_SERVICE" >/dev/null 2>&1
}

_wg_migrate_layout() {
	local old="$WG_DIR/$WG_IFACE.conf" unit="/etc/systemd/system/$WG_NAME.service" was_running=0
	[ -f "$old" ] || [ -f "$unit" ] || return 0
	systemctl cat "$WG_QUICK@.service" >/dev/null 2>&1 ||
		die_hint "$WG_QUICK@.service not found" "install.sh vpn"
	if [ -f "$unit" ]; then
		systemctl is-active --quiet "$WG_NAME" 2>/dev/null && was_running=1
		systemctl disable --now "$WG_NAME" >/dev/null 2>&1 || true
		rm -f "$unit"
		systemctl daemon-reload
		echo "  retired $WG_NAME in favour of $WG_SERVICE"
	fi
	if [ -f "$old" ]; then
		if [ -f "$WG_CONFIG" ]; then
			backup_file "$WG_CONFIG"
			echo "  $WG_CONFIG was not the seedex server config, backed up and replaced"
		fi
		mkdir -p "$WG_CONF_DIR"
		chmod 700 "$WG_CONF_DIR"
		mv "$old" "$WG_CONFIG"
		echo "  moved $old to $WG_CONFIG"
	fi
	_wg_enable_service
	[ "$was_running" = 0 ] || systemctl start "$WG_SERVICE"
}

wg_provision() {
	wg_profile "$1"
	need_root
	_wg_migrate_layout
	[ -f "$WG_CONFIG" ] || wg_genconfig "$WG_PROTO"
	_wg_enable_service
	vpn_host_provision
	firewall_allow "$(wg_port "$WG_PROTO")"
	firewall_route_allow "$WG_IFACE" "$WG_NAME"
}

wg_start() {
	wg_profile "$1"
	need_root
	if systemctl is-active --quiet "$WG_SERVICE"; then
		echo "$WG_PROTO: already running"
		return
	fi
	_wg_systemctl start
	log_change vpn "started $WG_PROTO"
	echo "$WG_PROTO: started"
}

wg_stop() {
	wg_profile "$1"
	need_root
	if ! systemctl is-active --quiet "$WG_SERVICE" 2>/dev/null; then
		echo "$WG_PROTO: already stopped"
		return
	fi
	_wg_systemctl stop
	log_change vpn "stopped $WG_PROTO"
	echo "$WG_PROTO: stopped"
}

wg_restart() {
	wg_profile "$1"
	need_root
	_wg_systemctl restart
	log_change vpn "restarted $WG_PROTO"
	echo "$WG_PROTO: restarted"
}

_wg_systemctl() {
	systemctl "$1" "$WG_SERVICE" 2>/dev/null ||
		die_hint "cannot $1 $WG_SERVICE" "sdx vpn logs"
}

wg_check_name() {
	case "$1" in
	"") usage_error "missing client name" "$2" ;;
	-*) usage_error "unknown option '$1'" "$2" ;;
	*[!A-Za-z0-9._-]*) usage_error "invalid client name '$1': letters, digits, dot, dash and underscore only" "$2" ;;
	esac
}

wg_upgrade() {
	wg_profile "$1"
	_wg_migrate_layout
	_wg_journal
	vpn_forwarding_enable || true
	! command -v ufw >/dev/null 2>&1 || firewall_rules
	_wg_hook maintain
}

wg_status() {
	wg_profile "$1"
	local up=0 f n=0
	systemctl is-active --quiet "$WG_SERVICE" 2>/dev/null && up=1
	printf '    %s %-14s %s/udp\n' "$(mark "$up")" "$WG_PROTO" "$WG_PORT"
	for f in "$WG_CLIENTS"/*.conf; do
		[ -f "$f" ] || continue
		printf '        %s\n' "$(basename "$f" .conf)"
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || printf '        %s\n' "no clients"
}

wg_config() {
	wg_profile "$1"
	[ -f "$WG_CONFIG" ] || return 0
	local server_ip pub
	server_ip=$(get_ip || echo unknown)
	pub=$(cat "$WG_DIR/.server_pubkey" 2>/dev/null || echo "<unknown>")
	section "$WG_TITLE (${WG_PORT}/udp):"
	field "Endpoint:" "${server_ip}:${WG_PORT}"
	field "Public Key:" "$pub"
	field "Network:" "${WG_NET}.0/24, ${WG_NET6}::/64"
	_wg_load_params
	_wg_hook params_print
	section "Clients:"
	local clients
	clients=$(wg_clients "$WG_PROTO")
	printf '%s\n' "${clients:-no clients}" | indent
}

_wg_lock() {
	mkdir -p "$WG_ROOT"
	exec 9>"$WG_ROOT/.$WG_PROTO.lock"
	flock 9
}

_wg_free_host() {
	awk -v net="$WG_NET." '
		/^[[:space:]]*AllowedIPs/ {
			n = split($0, f, /[ \t,=]+/)
			for (i = 1; i <= n; i++)
				if (index(f[i], net) == 1 && f[i] ~ /\/32$/) used[substr(f[i], length(net) + 1, length(f[i]) - length(net) - 3)] = 1
		}
		END { for (h = 2; h <= 254; h++) if (!(h in used)) { print h; exit } exit 1 }' "$WG_CONFIG"
}

wg_add() {
	wg_profile "$1"
	need_root
	_wg_lock
	local name="${2:-}"
	[ -f "$WG_CONFIG" ] || wg_provision "$WG_PROTO"

	local next
	next=$(cat "$WG_DIR/.next_client")
	next=$((next + 1))
	[ -n "$name" ] || {
		name="$WG_PROTO"
		[ "$next" -eq 1 ] || name="$WG_PROTO-$next"
		# A client named by hand may hold the number already.
		while [ -f "$WG_CLIENTS/$name.conf" ]; do
			next=$((next + 1))
			name="$WG_PROTO-$next"
		done
	}
	[ ! -f "$WG_CLIENTS/$name.conf" ] || die "$WG_PROTO client '$name' already exists"
	_wg_load_params

	local host
	host=$(_wg_free_host) || die "no free addresses left in ${WG_NET}.0/24"

	local priv pub psk server_pub server_ip addr allowed
	priv=$("$WG_TOOL" genkey)
	pub=$(echo "$priv" | "$WG_TOOL" pubkey)
	psk=$("$WG_TOOL" genpsk)
	server_pub=$(cat "$WG_DIR/.server_pubkey")
	server_ip=$(need_ip) || exit 1
	addr="${WG_NET}.${host}/32, ${WG_NET6}::${host}/128"
	allowed="${WG_NET}.${host}/32,${WG_NET6}::${host}/128"

	cat >>"$WG_CONFIG" <<EOF

# $name
[Peer]
PublicKey = $pub
PresharedKey = $psk
AllowedIPs = ${WG_NET}.${host}/32, ${WG_NET6}::${host}/128
EOF

	mkdir -p "$WG_CLIENTS"
	{
		echo "[Interface]"
		echo "PrivateKey = $priv"
		echo "Address = $addr"
		echo "DNS = 1.1.1.1, 1.0.0.1"
		_wg_hook params_block
		echo
		echo "[Peer]"
		echo "PublicKey = $server_pub"
		echo "PresharedKey = $psk"
		echo "Endpoint = ${server_ip}:${WG_PORT}"
		echo "AllowedIPs = 0.0.0.0/0, ::/0"
		echo "PersistentKeepalive = 25"
	} >"$WG_CLIENTS/$name.conf"
	chmod 600 "$WG_CLIENTS/$name.conf"
	echo "$next" >"$WG_DIR/.next_client"

	if ip link show "$WG_IFACE" &>/dev/null; then
		local pskfile="$WG_CONF_DIR/.psk.$$"
		(umask 077 && echo "$psk" >"$pskfile")
		"$WG_TOOL" set "$WG_IFACE" peer "$pub" preshared-key "$pskfile" allowed-ips "$allowed"
		rm -f "$pskfile"
	fi
	log_change vpn "added $WG_PROTO client '$name'"

	echo "added $WG_PROTO client '$name'"
	field "Config:" "$WG_CLIENTS/$name.conf"
}

_wg_client_pubkey() {
	awk -v want="# $1" '
		$0 == want { inblock = 1; next }
		inblock && /^# / { exit }
		inblock && /^PublicKey/ { print $3; exit }
	' "$WG_CONFIG"
}

_wg_drop_peer() {
	local tmp
	tmp=$(mktemp)
	awk -v want="# $1" '
		$0 == want { skip = 1; next }
		skip && /^# / { skip = 0 }
		!skip { print }
	' "$WG_CONFIG" | cat -s >"$tmp"
	cat "$tmp" >"$WG_CONFIG"
	rm -f "$tmp"
}

wg_remove() {
	wg_profile "$1"
	need_root
	_wg_lock
	shift
	local all=0 name
	[ "$1" != --all ] || all=1
	[ -f "$WG_CONFIG" ] || die "$WG_CONFIG not found"

	local -a targets=()
	local f
	if [ "$all" = 1 ]; then
		for f in "$WG_CLIENTS"/*.conf; do
			[ -f "$f" ] || continue
			targets+=("$(basename "$f" .conf)")
		done
	else
		for name in "$@"; do
			[ -f "$WG_CLIENTS/$name.conf" ] || die "$WG_PROTO client '$name' not found"
		done
		targets=("$@")
	fi

	backup_file "$WG_CONFIG"
	local c pub
	for c in "${targets[@]}"; do
		pub=$(_wg_client_pubkey "$c")
		_wg_drop_peer "$c"
		rm -f "$WG_CLIENTS/$c.conf"
		if [ -n "$pub" ] && ip link show "$WG_IFACE" &>/dev/null; then
			"$WG_TOOL" set "$WG_IFACE" peer "$pub" remove
		fi
		log_change vpn "removed $WG_PROTO client '$c'"
		echo "removed $WG_PROTO client '$c'"
	done
}

wg_clients() {
	wg_profile "$1"
	local f
	for f in "$WG_CLIENTS"/*.conf; do
		[ -f "$f" ] || continue
		basename "$f" .conf
	done
}

wg_export() {
	wg_profile "$1"
	local dir="$2" name c first=1 path
	shift 2
	local -a clients=()
	if [ $# -gt 0 ]; then
		for name in "$@"; do
			[ -f "$WG_CLIENTS/$name.conf" ] || die "$WG_PROTO client '$name' not found"
		done
		clients=("$@")
	else
		mapfile -t clients < <(wg_clients "$WG_PROTO")
		[ "${#clients[@]}" -gt 0 ] || die_hint "no clients" "sdx vpn add $WG_PROTO <name>"
	fi
	for c in "${clients[@]}"; do
		if [ -n "$dir" ]; then
			mkdir -p "$dir"
			path="$dir/$(config_basename "$WG_PROTO-$c").conf"
			cp "$WG_CLIENTS/$c.conf" "$path"
			chmod 600 "$path"
			echo "$path"
		else
			[ "$first" = 1 ] || echo
			echo "# $WG_PROTO $c"
			cat "$WG_CLIENTS/$c.conf"
			first=0
		fi
	done
}

# Points the Endpoint of every client config at the given address; the
# port stays. Prints how many configs changed.
wg_ip_sync() {
	wg_profile "$1"
	need_root
	_wg_lock
	local ip="$2" f host n=0
	for f in "$WG_CLIENTS"/*.conf; do
		[ -f "$f" ] || continue
		host=$(sed -n 's/^Endpoint = \(.*\):[0-9]*$/\1/p' "$f")
		[ -n "$host" ] && [ "$host" != "$ip" ] || continue
		sed -i "s/^Endpoint = .*:\([0-9]*\)$/Endpoint = $ip:\1/" "$f"
		n=$((n + 1))
	done
	[ "$n" = 0 ] || log_change vpn "updated $WG_PROTO client configs ($n, endpoint $ip)"
	echo "$n"
}

# What could fail a rotation, before it drops anything.
wg_rotate_check() {
	wg_profile "$1"
	command -v "$WG_TOOL" >/dev/null 2>&1 || die_hint "$WG_TOOL not found" "install.sh vpn"
	[ -f "$WG_CONFIG" ] || die "$WG_CONFIG not found"
}

wg_rotate() {
	wg_profile "$1"
	need_root
	local was_running=0
	systemctl is-active --quiet "$WG_SERVICE" 2>/dev/null && was_running=1
	[ "$was_running" = 0 ] || wg_stop "$WG_PROTO" >/dev/null
	backup_file "$WG_CONFIG"
	rm -f "$WG_CONFIG" "$WG_DIR/.next_client" "$WG_DIR/.server_pubkey"
	rm -rf "$WG_CLIENTS"
	_wg_hook params_reset
	wg_genconfig "$WG_PROTO" >/dev/null
	[ "$was_running" = 0 ] || wg_start "$WG_PROTO" >/dev/null
	log_change vpn "rotated $WG_PROTO credentials"
	echo "rotated $WG_PROTO credentials"
}
