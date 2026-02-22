#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACKS_DIR="${REPO_DIR}/stacks"
BASE_SRV="/srv"
MEDIA_DIR="${BASE_SRV}/media"

# The user who cloned the repo (when running with sudo)
TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

# Stacks to start (rootless by default)
ROOTLESS_STACKS=(jellyfin navidrome audiobookshelf nextcloud immich)
# Rootful stacks
ROOTFUL_STACKS=(pihole)

# Ports to open (LAN + tailscale0). Adjust anytime.
TCP_PORTS=(8096 4533 13378 8080 2283 3903 8081)
UDP_PORTS=(53)
TCP_PORTS_EXTRA=(53) # DNS also on TCP 53

# Service users (host-level ownership separation)
declare -A SVC_USERS=(
  [jellyfin]="svc-jellyfin"
  [navidrome]="svc-navidrome"
  [audiobookshelf]="svc-audiobookshelf"
  [nextcloud]="svc-nextcloud"
  [immich]="svc-immich"
  [pihole]="svc-pihole"
)

log()  { echo -e "\n\033[1;32m==>\033[0m $*"; }
warn() { echo -e "\n\033[1;33m==>\033[0m $*"; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Run as root: sudo $0"
    exit 1
  fi
}

run_as_user() {
  local user="$1"; shift
  sudo -u "$user" bash -lc "$*"
}

run_user_systemctl() {
  local user="$1"; shift
  local uid
  uid="$(id -u "$user")"

  # Ensure user manager exists (linger makes it start at boot; this starts it now)
  loginctl enable-linger "$user" >/dev/null 2>&1 || true
  systemctl start "user@${uid}.service" >/dev/null 2>&1 || true

  # Now call systemctl --user against the user's bus
  sudo -u "$user" \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
    /usr/bin/systemctl --user "$@"
}

install_packages() {
  log "Installing packages"
  apt-get update
  apt-get install -y \
    podman podman-compose \
    uidmap slirp4netns fuse-overlayfs \
    ufw jq curl ca-certificates openssl
}

install_tailscale_ready() {
  # Installs tailscale if available via apt repos; doesn't auto-auth (needs tailscale up)
  log "Installing Tailscale (ready, not auto-authenticated)"
  if ! command -v tailscale >/dev/null 2>&1; then
    # Debian package source may vary; simplest: official script
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  systemctl enable --now tailscaled || true
}

create_system_user() {
  local user="$1"
  if id -u "$user" >/dev/null 2>&1; then
    return 0
  fi
  useradd --system --create-home --home-dir "/var/lib/${user}" --shell /usr/sbin/nologin "$user"
}

ensure_dir_owned() {
  local path="$1" owner="$2" mode="${3:-0750}"
  mkdir -p "$path"
  chown -R "$owner:$owner" "$path"
  chmod "$mode" "$path"
}

copy_env_if_missing() {
  local stack="$1"
  local src="${STACKS_DIR}/${stack}/.env.example"
  local dst="${STACKS_DIR}/${stack}/.env"

  if [[ -f "$src" && ! -f "$dst" ]]; then
    log "Creating ${dst} from .env.example with generated secrets"
    cp "$src" "$dst"

    # Replace common password keys automatically
    local pw

    # Replace any line that looks like *_PASSWORD=change_me...
    while read -r line; do
      if [[ "$line" =~ ^([A-Z0-9_]*PASSWORD)= ]]; then
        key="${BASH_REMATCH[1]}"
        pw="$(generate_password)"
        sed -i "s|^${key}=.*|${key}=${pw}|" "$dst"
        echo "  Generated password for ${key}"
      fi
    done < "$src"

  fi
}

enable_linger() {
  log "Enabling systemd lingering for ${TARGET_USER} (so rootless stacks start at boot)"
  loginctl enable-linger "$TARGET_USER"
}

generate_password() {
  # 32 characters URL-safe
  openssl rand -base64 32 | tr -d '=+/' | cut -c1-32
}

write_user_systemd_template() {
  log "Writing systemd user template unit (stack-compose@.service)"
  local unit_dir="${TARGET_HOME}/.config/systemd/user"
  mkdir -p "$unit_dir"
  cat > "${unit_dir}/stack-compose@.service" <<EOF
[Unit]
Description=Podman Compose stack: %i
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${REPO_DIR}/stacks/%i
ExecStart=/usr/bin/podman-compose up -d
ExecStop=/usr/bin/podman-compose down
TimeoutStartSec=0

[Install]
WantedBy=default.target
EOF
  chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.config/systemd"
}

enable_rootless_stack_units() {
  log "Enabling rootless stacks as systemd user services"
  run_user_systemctl "$TARGET_USER" daemon-reload

  for s in "${ROOTLESS_STACKS[@]}"; do
    if [[ -d "${STACKS_DIR}/${s}" ]]; then
      run_user_systemctl "$TARGET_USER" enable --now "stack-compose@${s}.service"
    fi
  done
}

write_rootful_pihole_unit() {
  log "Writing systemd system unit for Pi-hole (rootful)"
  cat > /etc/systemd/system/pihole-compose.service <<EOF
[Unit]
Description=Podman Compose stack: pihole (rootful)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${REPO_DIR}/stacks/pihole
ExecStart=/usr/bin/podman-compose up -d
ExecStop=/usr/bin/podman-compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now pihole-compose.service
}

detect_lan_subnet() {
  # Picks the primary default route interface and infers /24 subnet from it
  local route iface ip
  route="$(ip route show default | head -n1 || true)"
  iface="$(awk '{for(i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}' <<<"$route")"
  ip="$(ip -4 addr show dev "$iface" | awk '/inet /{print $2}' | head -n1 || true)"
  if [[ -z "$ip" ]]; then
    echo ""
    return 0
  fi
  # Convert a.b.c.d/nn -> a.b.c.0/24 (good enough for home LAN)
  echo "$(cut -d. -f1-3 <<<"${ip%/*}").0/24"
}

setup_ufw() {
  log "Configuring UFW for LAN + Tailscale"
  ufw --force enable

  local lan_subnet
  lan_subnet="$(detect_lan_subnet)"
  if [[ -z "$lan_subnet" ]]; then
    warn "Could not detect LAN subnet automatically; skipping LAN subnet-scoped rules."
  else
    log "Detected LAN subnet: ${lan_subnet}"
    for p in "${TCP_PORTS[@]}" "${TCP_PORTS_EXTRA[@]}"; do
      ufw allow from "$lan_subnet" to any port "$p" proto tcp
    done
    for p in "${UDP_PORTS[@]}"; do
      ufw allow from "$lan_subnet" to any port "$p" proto udp
    done
  fi

  # Tailscale interface rules (work once tailscale0 exists; harmless if not yet up)
  for p in "${TCP_PORTS[@]}" "${TCP_PORTS_EXTRA[@]}"; do
    ufw allow in on tailscale0 to any port "$p" proto tcp || true
  done
  for p in "${UDP_PORTS[@]}"; do
    ufw allow in on tailscale0 to any port "$p" proto udp || true
  done

  ufw reload
}

check_dns_port_conflict() {
  if ss -ltnup | grep -q ':53 '; then
    warn "Something is listening on port 53 already. Pi-hole may fail to start."
    ss -ltnup | grep ':53 ' || true
    warn "If this is systemd-resolved, you may need to disable/reconfigure it before using Pi-hole as DNS."
  fi
}

create_dirs_and_users() {
  log "Creating service users"
  for k in "${!SVC_USERS[@]}"; do
    create_system_user "${SVC_USERS[$k]}"
  done

  log "Creating /srv layout"
  mkdir -p "${MEDIA_DIR}"
  chmod 0755 "${MEDIA_DIR}"
  mkdir -p "${MEDIA_DIR}/"{movies,tv,music,audiobooks,podcasts}
  chmod -R 0755 "${MEDIA_DIR}"

  # Per-service dirs (owned by service users where it matters)
  ensure_dir_owned "${BASE_SRV}/jellyfin/config" "${SVC_USERS[jellyfin]}" 0750
  ensure_dir_owned "${BASE_SRV}/jellyfin/cache"  "${SVC_USERS[jellyfin]}" 0750

  ensure_dir_owned "${BASE_SRV}/navidrome/data"  "${SVC_USERS[navidrome]}" 0750

  ensure_dir_owned "${BASE_SRV}/audiobookshelf/config"   "${SVC_USERS[audiobookshelf]}" 0750
  ensure_dir_owned "${BASE_SRV}/audiobookshelf/metadata" "${SVC_USERS[audiobookshelf]}" 0750

  ensure_dir_owned "${BASE_SRV}/nextcloud/app"  "${SVC_USERS[nextcloud]}" 0750
  ensure_dir_owned "${BASE_SRV}/nextcloud/data" "${SVC_USERS[nextcloud]}" 0750

  ensure_dir_owned "${BASE_SRV}/immich/upload" "${SVC_USERS[immich]}" 0750

  # Pi-hole (rootful)
  mkdir -p "${BASE_SRV}/pihole/"{etc-pihole,etc-dnsmasq.d}
  chown -R root:root "${BASE_SRV}/pihole"
  chmod -R 0750 "${BASE_SRV}/pihole"
}

ensure_env_files() {
  log "Ensuring .env files exist (copying from .env.example where missing)"
  for s in "${ROOTLESS_STACKS[@]}" "${ROOTFUL_STACKS[@]}"; do
    [[ -d "${STACKS_DIR}/${s}" ]] && copy_env_if_missing "$s"
  done
}

main() {
  require_root
  install_packages
  install_tailscale_ready
  create_dirs_and_users
  ensure_env_files

  setup_ufw
  check_dns_port_conflict

  enable_linger
  write_user_systemd_template
  enable_rootless_stack_units

  if [[ -d "${STACKS_DIR}/pihole" ]]; then
    write_rootful_pihole_unit
  fi

  log "All stacks enabled for auto-start on reboot."
  echo
  echo "LAN URLs:"
  echo "  Jellyfin:       http://<server-ip>:8096"
  echo "  Navidrome:      http://<server-ip>:4533"
  echo "  Audiobookshelf: http://<server-ip>:13378"
  echo "  Nextcloud:      http://<server-ip>:8080"
  echo "  Immich:         http://<server-ip>:2283"
  echo "  Pi-hole:        http://<server-ip>:8081/admin"
  echo
  echo "Tailscale:"
  echo "  Run: sudo tailscale up"
  echo "  Then use the same ports via the Tailscale IP."
  echo
  warn "IMPORTANT: edit stack secrets in stacks/*/.env before putting this into real use."
}

main "$@"