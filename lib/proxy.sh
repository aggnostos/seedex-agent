# shellcheck shell=bash

SVC_ENTRIES="protocols"
SVC_ACTIONS="status start stop restart config export rotate add remove"

SING_BOX_VERSION="1.14.0"
SING_BOX_SHA256_amd64="2375de6999f4f56ab46b4fc5ddf26a6aba1d3e61a0f4e7ddec2f4690457d5f63"
SING_BOX_SHA256_arm64="04d9b40bc98dc55b6f509ce3292145c65478f65866bea64826ebb2f382385088"

BINARY="/usr/local/bin/sing-box"
CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="$CONFIG_DIR/config.json"
PROTO_DIR="$CONFIG_DIR/protocols"
CERT_FILE="$CONFIG_DIR/cert.pem"
KEY_FILE="$CONFIG_DIR/key.pem"

SERVICE="sing-box"
SERVICE_FILE="/etc/systemd/system/${SERVICE}.service"

SEEDEX_SNI_POOL="${SEEDEX_SNI_POOL:-www.microsoft.com www.apple.com www.amazon.com dl.google.com www.bing.com www.icloud.com}"

_valid_sni() {
	case "$1" in
	"" | -* | .* | *. | *[!A-Za-z0-9.-]*) return 1 ;;
	*.*) return 0 ;;
	esac
	return 1
}

_pick_sni() {
	local exclude="${1:-}" candidates="" c n i
	for c in $SEEDEX_SNI_POOL; do
		[ "$c" = "$exclude" ] && continue
		candidates="$candidates $c"
	done
	# shellcheck disable=SC2086
	set -- $candidates
	# shellcheck disable=SC2086
	[ $# -gt 0 ] || set -- $SEEDEX_SNI_POOL
	n=$#
	[ "$n" -gt 0 ] || die "SEEDEX_SNI_POOL is empty"
	i=$(_rand_between 1 "$n")
	eval "echo \"\${$i}\""
}

_gen_uuid() { cat /proc/sys/kernel/random/uuid; }
_gen_ss_key() { head -c 32 /dev/urandom | base64; }
_gen_hex() { head -c $(($1 / 2)) /dev/urandom | od -An -tx1 | tr -d ' \n' | head -c "$1"; }
_gen_password() { head -c 24 /dev/urandom | base64 | tr '+/' '-_' | tr -d '='; }
_gen_short_id() { _gen_hex 8; }

_install_packages() {
	need_root

	if [ -x "$BINARY" ] && $BINARY version 2>/dev/null | grep -q "$SING_BOX_VERSION"; then
		echo "sing-box v${SING_BOX_VERSION} already installed"
		return
	fi

	local arch arch_name
	arch=$(uname -m)
	case "$arch" in
	x86_64) arch_name="amd64" ;;
	aarch64) arch_name="arm64" ;;
	*) die "unsupported architecture: $arch" ;;
	esac

	local want got
	eval "want=\${SING_BOX_SHA256_${arch_name}:-}"
	[ -n "$want" ] || die "no pinned SHA256 for sing-box ${SING_BOX_VERSION} (${arch_name})
refusing to install an unverified binary; set SING_BOX_SHA256_${arch_name} in lib/proxy.sh"

	echo "Downloading sing-box v${SING_BOX_VERSION} (${arch_name})..."
	wget -q "https://github.com/SagerNet/sing-box/releases/download/v${SING_BOX_VERSION}/sing-box-${SING_BOX_VERSION}-linux-${arch_name}.tar.gz" -O /tmp/sing-box.tar.gz || {
		rm -f /tmp/sing-box.tar.gz
		die_hint "cannot download sing-box v${SING_BOX_VERSION}" "check outbound access to github.com"
	}

	got=$(sha256sum /tmp/sing-box.tar.gz | awk '{print $1}')
	if [ "$got" != "$want" ]; then
		rm -f /tmp/sing-box.tar.gz
		die "sing-box tarball does not match the pinned checksum
  expected $want
  got      $got"
	fi

	tar xzf /tmp/sing-box.tar.gz -C /tmp
	install -m 0755 "/tmp/sing-box-${SING_BOX_VERSION}-linux-${arch_name}/sing-box" "$BINARY.new"
	mv -f "$BINARY.new" "$BINARY"
	rm -rf /tmp/sing-box.tar.gz "/tmp/sing-box-${SING_BOX_VERSION}-linux-${arch_name}"

	echo "Installed: $($BINARY version | head -1)"
}

svc_upgrade() {
	local restart=1
	[ -x "$BINARY" ] && $BINARY version 2>/dev/null | grep -q "$SING_BOX_VERSION" && restart=0
	_install_packages
	[ ! -f "$SERVICE_FILE" ] || _write_unit
	# A config of an earlier version keeps the log in a file.
	if [ -f "$CONFIG_FILE" ] && jq -e '.log.output' "$CONFIG_FILE" >/dev/null 2>&1; then
		_render_config
		restart=1
	fi
	[ "$restart" = 1 ] || return 0
	systemctl is-active --quiet "$SERVICE" 2>/dev/null || return 0
	$BINARY check -c "$CONFIG_FILE" ||
		die "the config fails 'sing-box check' with v${SING_BOX_VERSION}, sing-box keeps running the old binary until restarted"
	systemctl restart "$SERVICE"
	echo "restarted sing-box (v${SING_BOX_VERSION})"
}

PROXY_PROTOCOLS="vless trojan shadowsocks shadowtls vmess hysteria2 tuic anytls"
SS_METHOD="2022-blake3-aes-256-gcm"

_proto_supported() {
	case " $PROXY_PROTOCOLS " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

_proto_check() {
	case "$1" in
	"") usage_error "missing protocol" "$2" ;;
	-*) usage_error "unknown option '$1'" "$2" ;;
	esac
	_proto_supported "$1" || usage_error "unknown protocol '$1', one of: $PROXY_PROTOCOLS" "$2"
}

_proto_need() {
	_proto_configured "$1" || die_hint "$1 is not configured" "sdx proxy add $1 <port>"
}

_proto_transport() {
	case "$1" in
	hysteria2 | tuic) echo udp ;;
	shadowsocks) echo "tcp udp" ;;
	*) echo tcp ;;
	esac
}

_proto_needs_cert() {
	case "$1" in
	trojan | vmess | hysteria2 | tuic | anytls) return 0 ;;
	esac
	return 1
}

_proto_file() { printf '%s/%s.json\n' "$PROTO_DIR" "$1"; }

_proto_configured() { [ -f "$(_proto_file "$1")" ]; }

_proto_list() {
	local f
	for f in "$PROTO_DIR"/*.json; do
		[ -f "$f" ] || continue
		f="${f##*/}"
		echo "${f%.json}"
	done
}

_proto_get() { jq -r --arg k "$2" '.[$k] // empty' "$(_proto_file "$1")"; }

_proto_port_specs() {
	local p t
	for p in $(_proto_list); do
		for t in $(_proto_transport "$p"); do
			printf '%s/%s:seedex-proxy-%s\n' "$(_proto_get "$p" port)" "$t" "$p"
		done
	done
}

_port_used_by_host() {
	local lib="${SEEDEX_LIB:-/usr/local/lib/seedex}" p
	{
		for p in $(ssh_ports); do
			echo "$p/tcp:SSH"
		done
		# shellcheck disable=SC1090,SC1091
		(
			. "$lib/vpn.sh"
			_vpn_port_specs
		)
		# shellcheck disable=SC1090,SC1091
		(
			. "$lib/link.sh"
			echo "$LINK_PORT/tcp:seedex-link"
		)
	} | awk -F: -v s="$1" '$1 == s && !found { print $2; found = 1 } END { exit !found }'
}

# A TCP protocol and a UDP one share a port: vless and hysteria2 on 443.
_port_taken_by() {
	local p t
	for p in $(_proto_list); do
		[ "$p" = "$2" ] && continue
		[ "$(_proto_get "$p" port)" = "$1" ] || continue
		for t in $(_proto_transport "$p"); do
			case " $(_proto_transport "$2") " in
			*" $t "*)
				echo "$p"
				return 0
				;;
			esac
		done
	done
	return 1
}

_ensure_cert() {
	[ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ] && return 0
	local sni
	sni="${SEEDEX_TLS_SNI:-$(_pick_sni)}"
	_valid_sni "$sni" || die "not a valid SNI hostname: '$sni'"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
		-keyout "$KEY_FILE" -out "$CERT_FILE" \
		-days 3650 -nodes -subj "/CN=${sni}" \
		-addext "subjectAltName=DNS:${sni}" 2>/dev/null
	chmod 600 "$KEY_FILE"
	echo "generated TLS certificate ($sni)"
}

_cert_sni() {
	openssl x509 -in "$CERT_FILE" -noout -subject 2>/dev/null | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p'
}

_server_cert() {
	[ -f "$CERT_FILE" ] || die "server certificate not found at $CERT_FILE"
	cat "$CERT_FILE"
}

_gen_proto() {
	local proto="$1" port="$2" sni keypair
	case "$proto" in
	vless)
		keypair=$($BINARY generate reality-keypair)
		sni="${SEEDEX_REALITY_SNI:-$(_pick_sni)}"
		_valid_sni "$sni" || die "not a valid SNI hostname: '$sni'"
		jq -n --argjson port "$port" --arg uuid "$(_gen_uuid)" --arg sni "$sni" \
			--arg priv "$(echo "$keypair" | grep -i private | awk '{print $NF}')" \
			--arg pub "$(echo "$keypair" | grep -i public | awk '{print $NF}')" \
			--arg sid "$(_gen_short_id)" \
			'{port: $port, uuid: $uuid, sni: $sni, private_key: $priv, public_key: $pub, short_id: $sid}'
		;;
	shadowtls)
		sni="${SEEDEX_SHADOWTLS_SNI:-$(_pick_sni)}"
		_valid_sni "$sni" || die "not a valid SNI hostname: '$sni'"
		jq -n --argjson port "$port" --arg pw "$(_gen_password)" --arg sni "$sni" \
			--arg method "$SS_METHOD" --arg sspw "$(_gen_ss_key)" \
			'{port: $port, password: $pw, sni: $sni, ss_method: $method, ss_password: $sspw}'
		;;
	shadowsocks)
		jq -n --argjson port "$port" --arg method "$SS_METHOD" --arg pw "$(_gen_ss_key)" \
			'{port: $port, method: $method, password: $pw}'
		;;
	vmess)
		jq -n --argjson port "$port" --arg uuid "$(_gen_uuid)" '{port: $port, uuid: $uuid}'
		;;
	tuic)
		jq -n --argjson port "$port" --arg uuid "$(_gen_uuid)" --arg pw "$(_gen_password)" \
			'{port: $port, uuid: $uuid, password: $pw}'
		;;
	trojan | hysteria2 | anytls)
		jq -n --argjson port "$port" --arg pw "$(_gen_password)" '{port: $port, password: $pw}'
		;;
	*) die "unsupported protocol: $proto" ;;
	esac
}

_inbound() {
	local proto="$1" f
	f=$(_proto_file "$proto")
	case "$proto" in
	vless)
		jq '[{ type: "vless", tag: "vless-in", listen: "::", listen_port: .port,
		       users: [{ uuid: .uuid, flow: "xtls-rprx-vision" }],
		       tls: { enabled: true, server_name: .sni,
		              reality: { enabled: true, handshake: { server: .sni, server_port: 443 },
		                         private_key: .private_key, short_id: [.short_id] } } }]' "$f"
		;;
	shadowtls)
		jq '[{ type: "shadowtls", tag: "shadowtls-in", listen: "::", listen_port: .port, version: 3,
		       users: [{ password: .password }],
		       handshake: { server: .sni, server_port: 443 }, strict_mode: true, detour: "shadowtls-ss-in" },
		     { type: "shadowsocks", tag: "shadowtls-ss-in", listen: "127.0.0.1",
		       method: .ss_method, password: .ss_password }]' "$f"
		;;
	shadowsocks)
		jq '[{ type: "shadowsocks", tag: "shadowsocks-in", listen: "::", listen_port: .port,
		       method: .method, password: .password }]' "$f"
		;;
	trojan)
		jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" \
			'[{ type: "trojan", tag: "trojan-in", listen: "::", listen_port: .port,
			    users: [{ password: .password }],
			    tls: { enabled: true, certificate_path: $c, key_path: $k } }]' "$f"
		;;
	vmess)
		jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" \
			'[{ type: "vmess", tag: "vmess-in", listen: "::", listen_port: .port,
			    users: [{ uuid: .uuid }],
			    tls: { enabled: true, certificate_path: $c, key_path: $k } }]' "$f"
		;;
	hysteria2)
		jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" \
			'[{ type: "hysteria2", tag: "hysteria2-in", listen: "::", listen_port: .port,
			    users: [{ password: .password }],
			    tls: { enabled: true, certificate_path: $c, key_path: $k } }]' "$f"
		;;
	tuic)
		jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" \
			'[{ type: "tuic", tag: "tuic-in", listen: "::", listen_port: .port,
			    users: [{ uuid: .uuid, password: .password }], congestion_control: "bbr",
			    tls: { enabled: true, alpn: ["h3"], certificate_path: $c, key_path: $k } }]' "$f"
		;;
	anytls)
		jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" \
			'[{ type: "anytls", tag: "anytls-in", listen: "::", listen_port: .port,
			    users: [{ password: .password }],
			    tls: { enabled: true, certificate_path: $c, key_path: $k } }]' "$f"
		;;
	esac
}

_outbounds() {
	local proto="$1" f cert="" sni=""
	f=$(_proto_file "$proto")
	if _proto_needs_cert "$proto"; then
		cert=$(_server_cert) || return 1
		sni=$(_cert_sni)
	fi
	case "$proto" in
	vless)
		jq --arg s "$SERVER_IP" '[{ type: "vless", tag: "vless", server: $s, server_port: .port,
			uuid: .uuid, flow: "xtls-rprx-vision", packet_encoding: "xudp",
			tls: { enabled: true, server_name: .sni, utls: { enabled: true, fingerprint: "chrome" },
			       reality: { enabled: true, public_key: .public_key, short_id: .short_id } } }]' "$f"
		;;
	shadowtls)
		jq --arg s "$SERVER_IP" '[{ type: "shadowtls", tag: "shadowtls-transport", server: $s, server_port: .port,
			version: 3, password: .password, tls: { enabled: true, server_name: .sni } },
		  { type: "shadowsocks", tag: "shadowtls", server: $s, server_port: .port,
			method: .ss_method, password: .ss_password, detour: "shadowtls-transport",
			multiplex: { enabled: false } }]' "$f"
		;;
	shadowsocks)
		jq --arg s "$SERVER_IP" '[{ type: "shadowsocks", tag: "shadowsocks", server: $s, server_port: .port,
			method: .method, password: .password }]' "$f"
		;;
	trojan)
		jq --arg s "$SERVER_IP" --arg sni "$sni" --arg cert "$cert" '[{ type: "trojan", tag: "trojan",
			server: $s, server_port: .port, password: .password,
			tls: { enabled: true, server_name: $sni, certificate: ($cert | split("\n") | map(select(length > 0))) } }]' "$f"
		;;
	vmess)
		jq --arg s "$SERVER_IP" --arg sni "$sni" --arg cert "$cert" '[{ type: "vmess", tag: "vmess",
			server: $s, server_port: .port, uuid: .uuid, security: "auto",
			tls: { enabled: true, server_name: $sni, certificate: ($cert | split("\n") | map(select(length > 0))) } }]' "$f"
		;;
	hysteria2)
		jq --arg s "$SERVER_IP" --arg sni "$sni" --arg cert "$cert" '[{ type: "hysteria2", tag: "hysteria2",
			server: $s, server_port: .port, password: .password,
			tls: { enabled: true, server_name: $sni, certificate: ($cert | split("\n") | map(select(length > 0))) } }]' "$f"
		;;
	tuic)
		jq --arg s "$SERVER_IP" --arg sni "$sni" --arg cert "$cert" '[{ type: "tuic", tag: "tuic",
			server: $s, server_port: .port, uuid: .uuid, password: .password, congestion_control: "bbr",
			tls: { enabled: true, server_name: $sni, alpn: ["h3"], certificate: ($cert | split("\n") | map(select(length > 0))) } }]' "$f"
		;;
	anytls)
		jq --arg s "$SERVER_IP" --arg sni "$sni" --arg cert "$cert" '[{ type: "anytls", tag: "anytls",
			server: $s, server_port: .port, password: .password,
			idle_session_check_interval: "30s", idle_session_timeout: "30s", min_idle_session: 1,
			tls: { enabled: true, server_name: $sni, certificate: ($cert | split("\n") | map(select(length > 0))) } }]' "$f"
		;;
	esac
}

_render_config() {
	local p inbounds='[]' tmp
	for p in $(_proto_list); do
		inbounds=$(jq -n --argjson a "$inbounds" --argjson b "$(_inbound "$p")" '$a + $b')
	done
	tmp=$(mktemp)
	jq -n --argjson inbounds "$inbounds" '{
		log: { level: "info" },
		inbounds: $inbounds,
		outbounds: [{ type: "direct", tag: "direct" }]
	}' >"$tmp"
	if [ -x "$BINARY" ] && ! $BINARY check -c "$tmp" 2>/dev/null; then
		rm -f "$tmp"
		_apply_undo
		die "the new config fails 'sing-box check', nothing was changed"
	fi
	mv "$tmp" "$CONFIG_FILE"
	chmod 600 "$CONFIG_FILE"
}

_apply() {
	_render_config
	if systemctl is-active --quiet "$SERVICE"; then
		_systemctl restart
		_still_running
	elif systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
		_systemctl start
		_still_running
	fi
}

# Takes back what a failed apply brought in: the protocol add just wrote and
# opened, or the credentials rotate just replaced.
_apply_undo() {
	local p f
	if [ -n "${APPLY_UNDO:-}" ]; then
		rm -f "$(_proto_file "$APPLY_UNDO")"
		firewall_delete "seedex-proxy-$APPLY_UNDO"
	fi
	for p in ${APPLY_RESTORE:-}; do
		f=$(_proto_file "$p")
		[ ! -f "$f.prev" ] || mv -f "$f.prev" "$f"
	done
}

_still_running() {
	sleep 2
	systemctl is-active --quiet "$SERVICE" && return 0
	journalctl -u "$SERVICE" -n 5 --no-pager -o cat >&2 2>/dev/null
	if [ -n "${APPLY_UNDO:-}${APPLY_RESTORE:-}" ]; then
		local what
		if [ -n "${APPLY_UNDO:-}" ]; then
			what="$APPLY_UNDO, $APPLY_UNDO is removed again"
		else
			what="the new credentials, the previous ones are back"
		fi
		_apply_undo
		APPLY_UNDO="" APPLY_RESTORE=""
		if [ -n "$(_proto_list)" ]; then
			_render_config
			systemctl restart "$SERVICE"
		else
			systemctl stop "$SERVICE"
		fi
		die_hint "sing-box cannot start with $what" "sdx proxy logs"
	fi
	die_hint "sing-box stopped right after the start" "sdx proxy logs"
}

_need_server_ip() {
	[ -n "$SERVER_IP" ] || SERVER_IP=$(need_ip) || exit 1
}

_render_client_config() {
	local protocol="$1" outbounds
	_need_server_ip
	outbounds=$(_outbounds "$protocol") ||
		die "cannot render outbounds for $protocol"
	_client_config "$outbounds"
}

# Every protocol in one config, the server's single unit on a client.
_render_server_config() {
	local p o outbounds='[]'
	_need_server_ip
	for p in $(_proto_list); do
		o=$(_outbounds "$p") || die "cannot render outbounds for $p"
		outbounds=$(jq -n --argjson a "$outbounds" --argjson b "$o" '$a + $b')
	done
	_client_config "$outbounds"
}

# A client config over the given outbounds. Several entry outbounds go into
# a urltest group, which keeps the traffic on the fastest; a transport that
# another outbound runs over as its detour is no entry.
_client_config() {
	local outbounds="$1" server_cidrs='[]'
	case "$SERVER_IP" in
	"" | *[!0-9.]*) ;;
	*) server_cidrs="[\"${SERVER_IP}/32\"]" ;;
	esac

	jq -n --argjson outbounds "$outbounds" \
		--argjson cidrs "$server_cidrs" '
		[ $outbounds[] | .detour // empty ] as $legs
		| [ $outbounds[] | .tag | select(. as $t | $legs | index($t) | not) ] as $entries
		| (if ($entries | length) > 1 then "auto" else $entries[0] end) as $final
		| {
		  log: { level: "warn", timestamp: true },
		  dns: {
		    servers: [
		      { type: "https", tag: "remote-dns", server: "1.1.1.1",
		        path: "/dns-query", domain_resolver: "local-dns", detour: $final },
		      { type: "udp", tag: "local-dns", server: "1.0.0.1" }
		    ],
		    final: "remote-dns",
		    strategy: "ipv4_only"
		  },
		  inbounds: [
		    { type: "tun", tag: "tun-in", interface_name: "proxy0",
		      address: ["172.19.0.1/30"], auto_route: false, stack: "gvisor" }
		  ],
		  outbounds: ($outbounds
		    + (if ($entries | length) > 1
		       then [{ type: "urltest", tag: "auto", outbounds: $entries,
		               url: "https://www.gstatic.com/generate_204", interval: "1m" }]
		       else [] end)
		    + [{ type: "direct", tag: "direct" }]),
		  route: {
		    rules: [
		      { inbound: "tun-in", action: "sniff" },
		      { protocol: "dns", action: "hijack-dns" },
		      { ip_is_private: true, outbound: "direct" },
		      { ip_cidr: ($cidrs + ["1.0.0.1/32"]), outbound: "direct" }
		    ],
		    final: $final,
		    auto_detect_interface: true,
		    default_domain_resolver: "local-dns"
		  }
		}'
}

_uri_enc() { jq -rn --arg s "$1" '$s | @uri'; }

_render_link() {
	local protocol="$1" f tag sni
	_need_server_ip
	f=$(_proto_file "$protocol")
	tag=$(_uri_enc "$(config_basename "$protocol")")
	! _proto_needs_cert "$protocol" || sni=$(_cert_sni)
	case "$protocol" in
	vless)
		printf 'vless://%s@%s:%s?security=reality&encryption=none&pbk=%s&sid=%s&sni=%s&fp=chrome&flow=xtls-rprx-vision&type=tcp#%s\n' \
			"$(jq -r .uuid "$f")" "$SERVER_IP" "$(jq -r .port "$f")" \
			"$(_uri_enc "$(jq -r .public_key "$f")")" "$(jq -r .short_id "$f")" "$(jq -r .sni "$f")" "$tag"
		;;
	shadowsocks)
		printf 'ss://%s@%s:%s#%s\n' \
			"$(jq -r '"\(.method):\(.password)"' "$f" | tr -d '\n' | base64 -w0 | tr '+/' '-_' | tr -d '=')" \
			"$SERVER_IP" "$(jq -r .port "$f")" "$tag"
		;;
	trojan)
		printf 'trojan://%s@%s:%s?security=tls&sni=%s&allowInsecure=1&type=tcp#%s\n' \
			"$(_uri_enc "$(jq -r .password "$f")")" "$SERVER_IP" "$(jq -r .port "$f")" "$sni" "$tag"
		;;
	vmess)
		printf 'vmess://%s\n' "$(jq -c --arg ip "$SERVER_IP" --arg sni "$sni" --arg ps "$(config_basename "$protocol")" \
			'{v: "2", ps: $ps, add: $ip, port: (.port | tostring), id: .uuid, aid: "0", scy: "auto",
			  net: "tcp", type: "none", host: "", path: "", tls: "tls", sni: $sni, allowInsecure: true}' "$f" |
			tr -d '\n' | base64 -w0)"
		;;
	hysteria2)
		printf 'hysteria2://%s@%s:%s?sni=%s&insecure=1#%s\n' \
			"$(_uri_enc "$(jq -r .password "$f")")" "$SERVER_IP" "$(jq -r .port "$f")" "$sni" "$tag"
		;;
	tuic)
		printf 'tuic://%s:%s@%s:%s?sni=%s&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#%s\n' \
			"$(jq -r .uuid "$f")" "$(_uri_enc "$(jq -r .password "$f")")" "$SERVER_IP" "$(jq -r .port "$f")" "$sni" "$tag"
		;;
	anytls)
		printf 'anytls://%s@%s:%s?sni=%s&insecure=1#%s\n' \
			"$(_uri_enc "$(jq -r .password "$f")")" "$SERVER_IP" "$(jq -r .port "$f")" "$sni" "$tag"
		;;
	shadowtls)
		die_hint "shadowtls has no share link" "sdx proxy export shadowtls"
		;;
	esac
}

_write_client_config() {
	local dir="$1" name="$2" path
	shift 2
	mkdir -p "$dir"
	path="$dir/$(config_basename "$name").json"
	"$@" >"$path"
	chmod 600 "$path"
	echo "$path"
}

# What the server may show of a protocol: nothing that lets a client in.
_print_proto() {
	local p="$1" port
	port=$(_proto_get "$p" port)
	section "$p ($port/$(_proto_transport "$p" | tr ' ' '+')):"
	case "$p" in
	vless)
		field "Public Key:" "$(_proto_get "$p" public_key)"
		field "SNI:" "$(_proto_get "$p" sni)"
		;;
	shadowtls)
		field "SNI:" "$(_proto_get "$p" sni)"
		field "SS Method:" "$(_proto_get "$p" ss_method)"
		;;
	shadowsocks) field "Method:" "$(_proto_get "$p" method)" ;;
	esac
	if _proto_needs_cert "$p"; then
		field "SNI:" "$(_cert_sni)"
	fi
}

svc_add() {
	local proto="${1:-}" port="${2:-}" other t sig="sdx proxy add <protocol> <port>"
	_proto_check "$proto" "$sig"
	[ -n "$port" ] || usage_error "missing port" "$sig"
	case "$port" in
	*[!0-9]* | ??????*) usage_error "invalid port '$port'" "$sig" ;;
	esac
	port=$((10#$port))
	[ "$port" -ge 1 ] && [ "$port" -le 65535 ] || usage_error "invalid port '$port'" "$sig"
	[ $# -eq 2 ] || usage_error "unexpected argument '$3'" "$sig"
	need_root
	need_cmd jq
	need_cmd openssl
	[ -x "$BINARY" ] && [ -f "$SERVICE_FILE" ] || svc_provision >/dev/null
	! _proto_configured "$proto" ||
		die_hint "$proto is already configured on port $(_proto_get "$proto" port)" "sdx proxy remove $proto"
	other=$(_port_taken_by "$port" "$proto") && die "port $port is already used by $other"
	for t in $(_proto_transport "$proto"); do
		other=$(_port_used_by_host "$port/$t") && die "port $port/$t is already used by $other"
	done

	mkdir -p "$PROTO_DIR"
	chmod 700 "$PROTO_DIR"
	! _proto_needs_cert "$proto" || _ensure_cert
	_gen_proto "$proto" "$port" >"$(_proto_file "$proto")"
	chmod 600 "$(_proto_file "$proto")"

	local spec
	for spec in $(_proto_port_specs | grep "^${port}/"); do
		firewall_allow "$spec"
	done

	APPLY_UNDO="$proto"
	_apply
	APPLY_UNDO=""
	log_change proxy "added proxy protocol '$proto' (port $port)"
	echo "added proxy protocol '$proto' (port $port)"
}

svc_remove() {
	local proto sig="sdx proxy remove <protocol> …"
	local -A ports=()
	[ $# -gt 0 ] || usage_error "missing protocol" "$sig"
	for proto in "$@"; do
		_proto_check "$proto" "$sig"
	done
	need_root
	need_cmd jq
	for proto in "$@"; do
		_proto_need "$proto"
		ports[$proto]=$(_proto_get "$proto" port)
	done

	for proto in "$@"; do
		firewall_delete "seedex-proxy-$proto"
		rm -f "$(_proto_file "$proto")"
	done
	_apply
	for proto in "$@"; do
		log_change proxy "removed proxy protocol '$proto' (port ${ports[$proto]})"
		echo "removed proxy protocol '$proto' (port ${ports[$proto]})"
	done
}

svc_rotate() {
	local p port arg list yes=0 sig="sdx proxy rotate [--yes] [<protocol>]"
	local -a protocols=()
	for arg in "$@"; do
		case "$arg" in
		--yes | -y) yes=1 ;;
		*)
			_proto_check "$arg" "$sig"
			[ "${#protocols[@]}" -eq 0 ] || usage_error "unexpected argument '$arg'" "$sig"
			protocols+=("$arg")
			;;
		esac
	done
	need_root
	need_cmd jq
	if [ "${#protocols[@]}" -gt 0 ]; then
		_proto_need "${protocols[0]}"
		set -- "${protocols[@]}"
	else
		# shellcheck disable=SC2046
		set -- $(_proto_list)
		[ $# -gt 0 ] || {
			echo "no configured proxy protocols"
			return
		}
	fi
	[ -x "$BINARY" ] || die_hint "sing-box not found" "install.sh proxy"
	list="$*"
	[ "$yes" = 1 ] ||
		confirm "$sig" "rotate Proxy credentials for ${list// /, }? Existing clients stop working."
	for p in "$@"; do
		port=$(_proto_get "$p" port)
		backup_file "$(_proto_file "$p")"
		cp -p "$(_proto_file "$p")" "$(_proto_file "$p").prev"
		_gen_proto "$p" "$port" >"$(_proto_file "$p")"
		chmod 600 "$(_proto_file "$p")"
	done
	APPLY_RESTORE="$*"
	_apply
	APPLY_RESTORE=""
	for p in "$@"; do rm -f "$(_proto_file "$p").prev"; done
	for p in "$@"; do
		log_change proxy "rotated $p credentials"
		echo "rotated $p credentials"
	done
}

svc_export() {
	local protocol="" dir="" link=0 b64=0
	local sig="sdx proxy export [<protocol>] [-o <dir> | --output <dir> | --link [--base64]]"
	while [ $# -gt 0 ]; do
		case "$1" in
		-o | --output)
			[ -n "${2:-}" ] || usage_error "missing directory" "$sig"
			dir="${2%/}"
			dir="${dir:-/}"
			shift
			;;
		--link) link=1 ;;
		--base64) b64=1 ;;
		*)
			_proto_check "$1" "$sig"
			[ -z "$protocol" ] || usage_error "unexpected argument '$1'" "$sig"
			protocol="$1"
			;;
		esac
		shift
	done
	[ "$link" = 0 ] || [ -z "$dir" ] || usage_error "--link takes no directory" "$sig"
	[ "$b64" = 0 ] || [ "$link" = 1 ] || usage_error "--base64 needs --link" "$sig"
	need_cmd jq
	SERVER_IP=""

	if [ -n "$protocol" ]; then
		_proto_need "$protocol"
		set -- "$protocol"
	else
		# shellcheck disable=SC2046
		set -- $(_proto_list)
		[ $# -gt 0 ] || die_hint "no protocols configured" "sdx proxy add <protocol> <port>"
	fi

	if [ "$link" = 0 ] && [ -z "$protocol" ]; then
		if [ -n "$dir" ]; then
			_write_client_config "$dir" proxy _render_server_config
		else
			_render_server_config
		fi
		return
	fi

	local p skipped="" body=""
	for p in "$@"; do
		if [ "$link" = 1 ]; then
			if [ "$p" = shadowtls ] && [ $# -gt 1 ]; then
				skipped="${skipped:+$skipped }$p"
				continue
			fi
			if [ "$b64" = 1 ]; then
				body="${body}$(_render_link "$p")
"
			else
				_render_link "$p"
			fi
		elif [ -n "$dir" ]; then
			_write_client_config "$dir" "$p" _render_client_config "$p"
		else
			_render_client_config "$p"
		fi
	done
	[ -z "$body" ] || printf '%s\n' "$(printf '%s' "$body" | base64 -w0)"
	[ -z "$skipped" ] || warn "skipped $skipped: no share link"
}

svc_config() {
	need_cmd jq
	SERVER_IP=""
	_need_server_ip
	section "Server:"
	printf '  %s\n' "$SERVER_IP"
	local p n=0
	for p in $(_proto_list); do
		_print_proto "$p"
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || echo "no proxy protocols"
}

svc_provision() {
	need_root

	echo "[1/5] Checking sing-box..."
	_install_packages

	echo "[2/5] Setting up directories..."
	mkdir -p "$PROTO_DIR"
	chmod 700 "$PROTO_DIR"
	echo "  $PROTO_DIR"

	echo "[3/5] Rendering configuration..."
	if [ -f "$CONFIG_FILE" ]; then
		echo "  $CONFIG_FILE (kept)"
	else
		need_cmd jq
		_render_config
		echo "  $CONFIG_FILE (no protocols yet)"
	fi

	echo "[4/5] Installing service..."
	_install_service
	echo "  Service installed and enabled (starts on boot)"

	echo "[5/5] Configuring firewall..."
	# shellcheck disable=SC2046
	firewall_apply $(_proto_port_specs)
	echo "  Firewall configured"
}

_write_unit() {
	cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=sing-box proxy server
After=network.target

[Service]
Type=simple
ExecStart=$BINARY run --disable-color -c $CONFIG_FILE
SyslogIdentifier=seedex-proxy
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
	systemctl daemon-reload
}

_install_service() {
	_write_unit
	systemctl enable "$SERVICE" >/dev/null 2>&1
}

_systemctl() {
	systemctl "$1" "$SERVICE" 2>/dev/null ||
		die_hint "cannot $1 $SERVICE" "sdx proxy logs"
}

svc_units() {
	[ -z "$(_proto_list)" ] && ! systemctl is-active --quiet "$SERVICE" || echo "$SERVICE svc"
}

svc_start() {
	need_root
	if [ -z "$(_proto_list)" ]; then
		echo "proxy: not configured"
	elif systemctl is-active --quiet "$SERVICE"; then
		echo "proxy: already running"
	else
		_systemctl start
		log_change proxy "started"
		echo "proxy: started"
	fi
}

svc_stop() {
	need_root
	if systemctl is-active --quiet "$SERVICE"; then
		_systemctl stop
		log_change proxy "stopped"
		echo "proxy: stopped"
	elif [ -z "$(_proto_list)" ]; then
		echo "proxy: not configured"
	else
		echo "proxy: already stopped"
	fi
}

svc_restart() {
	need_root
	if [ -z "$(_proto_list)" ]; then
		echo "proxy: not configured"
	else
		_systemctl restart
		log_change proxy "restarted"
		echo "proxy: restarted"
	fi
}

svc_status() {
	local up=0
	systemctl is-active --quiet "$SERVICE" && up=1
	status_header "Proxy" "$up"
	if [ -f "$CONFIG_FILE" ] && [ -x "$BINARY" ] && ! $BINARY check -c "$CONFIG_FILE" &>/dev/null; then
		field "Config:" "invalid"
		hint "sdx proxy logs"
	fi
	local p n=0
	for p in $(_proto_list); do
		[ "$n" -gt 0 ] || echo "  Protocols:"
		printf '    %-14s %s/%s\n' "$p" "$(_proto_get "$p" port)" "$(_proto_transport "$p" | tr ' ' '+')"
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || field "Protocols:" "none"
}

svc_help() {
	cat <<EOF
start	Start the service
stop	Stop the service
restart	Restart the service
config	Show the server address, ports and protocol settings
add <protocol> <port>	Add a protocol and open its port; protocols:
	$PROXY_PROTOCOLS
remove <protocol> …	Remove protocols and close their ports
export [<protocol>] [-o <dir> | --output <dir> | --link [--base64]]	Print a client config with every protocol, or with one;
	-o writes it to a directory, --link prints share links,
	--base64 encodes them as a subscription
rotate [--yes] [<protocol>]	Issue new credentials, the ports stay
EOF
}

svc_dispatch() {
	local action="$1"
	shift

	case "$action" in
	start | stop | restart | status | config)
		no_args "sdx proxy $action" "$@"
		"svc_$action"
		;;
	add | remove | export | rotate) "svc_$action" "$@" ;;
	*) return 127 ;;
	esac
}
