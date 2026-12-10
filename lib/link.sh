# shellcheck shell=bash

SVC_ENTRIES="routers"
SVC_ACTIONS="status start stop restart add remove rotate"

LINK_DIR="/etc/seedex/link"
LINK_ROUTERS="$LINK_DIR/routers"
LINK_CERT="$LINK_DIR/cert.pem"
LINK_KEY="$LINK_DIR/key.pem"
LINK_PORT_DEFAULT="8282"

BINARY="/usr/local/bin/seedex-link"
RELEASES="https://github.com/aggnostos/seedex-agent/releases/download"
LINK_INSTALL_HINT="wget -O - https://github.com/aggnostos/seedex-agent/releases/latest/download/install.sh | bash -s link"

SERVICE="seedex-link"
SERVICE_FILE="/etc/systemd/system/${SERVICE}.service"

_link_installed_port() {
	[ -f "$SERVICE_FILE" ] || return 0
	sed -n 's/^ExecStart=.*-listen :\([0-9]*\).*/\1/p' "$SERVICE_FILE"
}

LINK_PORT="${SEEDEX_LINK_PORT:-$(_link_installed_port)}"
LINK_PORT="${LINK_PORT:-$LINK_PORT_DEFAULT}"

_arch() {
	case "$(uname -m)" in
	x86_64) echo amd64 ;;
	aarch64) echo arm64 ;;
	*) die "unsupported architecture: $(uname -m)" ;;
	esac
}

_binary_version() {
	[ -x "$BINARY" ] && "$BINARY" -version 2>/dev/null || true
}

_install_binary() {
	need_root
	local arch name local_build tmp
	arch=$(_arch)
	name="seedex-link_linux_${arch}"
	local_build="${SEEDEX_BUILD_DIR:-}/$name"

	if [ "$(_binary_version)" = "$SEEDEX_VERSION" ] && [ ! -f "$local_build" ]; then
		echo "seedex-link v${SEEDEX_VERSION} already installed"
		return
	fi

	if [ -f "$local_build" ]; then
		install -m 0755 "$local_build" "$BINARY.new"
	else
		echo "Downloading seedex-link v${SEEDEX_VERSION} (${arch})..."
		tmp=$(mktemp -d)
		if ! wget -q -O "$tmp/$name" "$RELEASES/v${SEEDEX_VERSION}/$name" ||
			! wget -q -O "$tmp/checksums.txt" "$RELEASES/v${SEEDEX_VERSION}/checksums.txt"; then
			rm -rf "$tmp"
			die_hint "cannot download seedex-link v${SEEDEX_VERSION}" "check outbound access to github.com"
		fi
		(cd "$tmp" && grep " $name\$" checksums.txt | sha256sum -c --status) || {
			rm -rf "$tmp"
			die "seedex-link does not match the published checksum"
		}
		install -m 0755 "$tmp/$name" "$BINARY.new"
		rm -rf "$tmp"
	fi
	mv -f "$BINARY.new" "$BINARY"
	echo "Installed: seedex-link $(_binary_version)"
}

_gen_cert() {
	[ -f "$LINK_CERT" ] && [ -f "$LINK_KEY" ] && return 0
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
		-keyout "$LINK_KEY" -out "$LINK_CERT" \
		-days 3650 -nodes -subj "/CN=seedex-link" 2>/dev/null ||
		die "cannot generate the API certificate"
	chmod 600 "$LINK_KEY"
	echo "  Certificate generated"
}

_fingerprint() {
	[ -f "$LINK_CERT" ] || return 1
	printf 'sha256//%s\n' "$(openssl x509 -in "$LINK_CERT" -pubkey -noout |
		openssl pkey -pubin -outform der 2>/dev/null |
		openssl dgst -sha256 -binary | base64)"
}

# <port>
_write_unit() {
	cat >"$SERVICE_FILE" <<EOU
[Unit]
Description=Seedex link API
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BINARY -listen :$1 -dir $LINK_DIR
SyslogIdentifier=seedex-link
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOU
	systemctl daemon-reload
}

_install_service() {
	_write_unit "$LINK_PORT"
	systemctl enable "$SERVICE" >/dev/null 2>&1
}

# A server installed without the link has no binary, and a unit for it would
# fail at every boot: start, stop and restart leave it alone.
_link_absent() {
	[ ! -x "$BINARY" ] || return 1
	echo "link: not configured"
}

_ensure_service() {
	[ -f "$SERVICE_FILE" ] || _install_service
}

_routers() {
	local f
	for f in "$LINK_ROUTERS"/*.token; do
		[ -f "$f" ] || continue
		f="${f##*/}"
		echo "${f%.token}"
	done
}

_check_name() {
	case "$1" in
	"") usage_error "missing router name" "$2" ;;
	-*) usage_error "unknown option '$1'" "$2" ;;
	*[!A-Za-z0-9._-]*) usage_error "invalid router name '$1': letters, digits, dot, dash and underscore only" "$2" ;;
	esac
}

svc_provision() {
	need_root
	need_cmd openssl

	echo "[1/4] Checking seedex-link..."
	_install_binary

	echo "[2/4] Setting up directories and certificate..."
	mkdir -p "$LINK_ROUTERS"
	chmod 700 "$LINK_DIR" "$LINK_ROUTERS"
	_gen_cert
	echo "  $LINK_DIR"

	echo "[3/4] Installing service..."
	_install_service
	echo "  Service installed and enabled (starts on boot)"

	echo "[4/4] Configuring firewall..."
	firewall_allow "${LINK_PORT}/tcp:seedex-link"
	echo "  Firewall configured"
}

svc_upgrade() {
	[ -x "$BINARY" ] || return 0
	local local_build port
	# An update keeps the port the unit has, whatever the environment says.
	port=$(_link_installed_port)
	if [ -n "$port" ]; then
		_write_unit "$port"
	else
		warn "cannot determine installed Link port"
		hint "check ExecStart in $SERVICE.service"
	fi
	local_build="${SEEDEX_BUILD_DIR:-}/seedex-link_linux_$(_arch)"
	[ "$(_binary_version)" != "$SEEDEX_VERSION" ] || [ -f "$local_build" ] || return 0
	_install_binary
	systemctl is-active --quiet "$SERVICE" || return 0
	systemctl restart "$SERVICE"
	echo "seedex-link restarted on v$(_binary_version)"
}

_systemctl() {
	systemctl "$1" "$SERVICE" 2>/dev/null ||
		die_hint "cannot $1 $SERVICE" "sdx link logs"
}

svc_units() {
	[ ! -x "$BINARY" ] || echo "$SERVICE svc"
}

svc_start() {
	need_root
	! _link_absent || return 0
	_ensure_service
	if systemctl is-active --quiet "$SERVICE"; then
		echo "link: already running"
	else
		_systemctl start
		log_change link "started"
		echo "link: started"
	fi
}

svc_stop() {
	need_root
	! _link_absent || return 0
	_ensure_service
	if systemctl is-active --quiet "$SERVICE"; then
		_systemctl stop
		log_change link "stopped"
		echo "link: stopped"
	else
		echo "link: already stopped"
	fi
}

svc_restart() {
	need_root
	! _link_absent || return 0
	_ensure_service
	_systemctl restart
	log_change link "restarted"
	echo "link: restarted"
}

svc_status() {
	local up=0 r n=0
	systemctl is-active --quiet "$SERVICE" && up=1
	status_header "Link" "$up"
	field "Port:" "${LINK_PORT}/tcp"
	if [ -f "$LINK_CERT" ]; then
		field "Fingerprint:" "$(_fingerprint)"
	else
		field "Certificate:" "missing"
	fi
	for r in $(_routers); do
		[ "$n" -gt 0 ] || echo "  Routers:"
		printf '    %s\n' "$r"
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || field "Routers:" "none"
}

svc_add() {
	local router="${1:-}" token sig="sdx link add <router>"
	_check_name "$router" "$sig"
	shift
	no_args "$sig" "$@"
	need_root
	[ -f "$LINK_CERT" ] || die_hint "link is not configured" "$LINK_INSTALL_HINT"
	[ ! -f "$LINK_ROUTERS/$router.token" ] || die_hint "router '$router' already exists" "sdx link remove $router"

	local url fp
	url="https://$(need_ip):${LINK_PORT}" || exit 1
	token=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')
	mkdir -p "$LINK_ROUTERS"
	chmod 700 "$LINK_ROUTERS"
	printf '%s' "$token" | sha256sum | awk '{print $1}' >"$LINK_ROUTERS/$router.token"
	chmod 600 "$LINK_ROUTERS/$router.token"

	fp=$(_fingerprint)
	log_change link "added router '$router'"
	echo "added router '$router'"
	echo
	printf '%-13s %s\n' "URL:" "$url"
	printf '%-13s %s\n' "Token:" "$token"
	printf '%-13s %s\n' "Fingerprint:" "$fp"
	echo
	echo "On the router, run:"
	echo
	# The box keeps the name as a UCI section, which takes no dashes.
	echo "  sdx link add $(server_name | tr - _) $url $token $fp"
	echo
	echo "The token is shown once; pair again to get a new one."
}

svc_remove() {
	local router sig="sdx link remove <router> …"
	[ $# -gt 0 ] || usage_error "missing router name" "$sig"
	for router in "$@"; do
		_check_name "$router" "$sig"
	done
	need_root
	for router in "$@"; do
		[ -f "$LINK_ROUTERS/$router.token" ] || die "router '$router' not found"
	done
	for router in "$@"; do
		rm -f "${LINK_ROUTERS:?}/${router:?}.token"
		log_change link "removed router '$router'"
		echo "removed router '$router'"
	done
}

svc_rotate() {
	local yes=0 sig="sdx link rotate [--yes]"
	case "${1:-}" in
	--yes | -y)
		yes=1
		shift
		;;
	esac
	no_args "$sig" "$@"
	need_root
	need_cmd openssl
	[ -f "$LINK_CERT" ] || die_hint "link is not configured" "$LINK_INSTALL_HINT"
	[ "$yes" = 1 ] || confirm "$sig" "rotate the Link certificate? Every router must pair again."
	rm -f "${LINK_CERT:?}" "${LINK_KEY:?}"
	_gen_cert >/dev/null
	! systemctl is-active --quiet "$SERVICE" || _systemctl restart
	log_change link "rotated link certificate"
	echo "rotated link certificate ($(_fingerprint))"
}

svc_help() {
	cat <<EOF
start	Start the service
stop	Stop the service
restart	Restart the service
add <router>	Pair a router: prints the command to run on it
remove <router> …	Unpair routers
rotate [--yes]	Issue a new certificate: every router must pair again
EOF
}

svc_dispatch() {
	local action="$1"
	shift

	case "$action" in
	start | stop | restart | status)
		no_args "sdx link $action" "$@"
		"svc_$action"
		;;
	add | remove | rotate) "svc_$action" "$@" ;;
	*) return 127 ;;
	esac
}
