#!/usr/bin/env bash
# =============================================================================
#  deploy-amp.sh
#
#  Deploy CubeCoders AMP (https://cubecoders.com/AMP) inside a Debian LXC
#  container on Proxmox VE.
#
#  Run on the PROXMOX HOST as root:
#      scp deploy-amp.sh root@pve:/root/
#      ssh root@pve 'bash /root/deploy-amp.sh'
#
#  What it does
#    1. Picks the newest Debian 12 (or 13) LXC template, downloads it if needed
#    2. Creates an unprivileged LXC container (nesting + keyctl enabled)
#    3. Installs SSH access, extra packages and an optional non-root user
#    4. Installs AMP inside it with the official GetAMP installer in
#       unattended mode (USE_ANSWERS=y)
#    5. Optionally installs Docker inside the CT, so AMP creates every game
#       server as a Docker container ("container" instances)
#    6. Waits until the AMP web panel answers on port 8086
#
#  Everything is configurable through the variables below (or the environment).
# =============================================================================

set -euo pipefail

# ----------------------------------------------------------------------------
#  Container settings
# ----------------------------------------------------------------------------
CTID="${CTID:-110}"                          # Proxmox container ID (must be free)
CT_HOSTNAME="${CT_HOSTNAME:-amp}"
CT_CORES="${CT_CORES:-4}"
CT_MEMORY="${CT_MEMORY:-4096}"               # MiB
CT_SWAP="${CT_SWAP:-1024}"                   # MiB
CT_DISK="${CT_DISK:-64}"                     # GiB (game servers need room)
CT_STORAGE="${CT_STORAGE:-local-lvm}"        # storage for the rootfs
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}" # storage for the vztmpl
DEBIAN_MAJOR="${DEBIAN_MAJOR:-12}"           # 12 = bookworm, 13 = trixie

CT_TEMPLATE="${CT_TEMPLATE:-}"               # exact template filename override, e.g.
                                             # debian-12-standard_12.7-1_amd64.tar.zst
CT_ARCH="${CT_ARCH:-amd64}"
CT_UNPRIVILEGED="${CT_UNPRIVILEGED:-1}"      # 1 = unprivileged, 0 = privileged
CT_ONBOOT="${CT_ONBOOT:-1}"
CT_PROTECTION="${CT_PROTECTION:-0}"
CT_TAGS="${CT_TAGS:-amp}"                    # semicolon separated, e.g. "amp;games"
CT_POOL="${CT_POOL:-}"                       # optional Proxmox resource pool
CT_DESCRIPTION="${CT_DESCRIPTION:-CubeCoders AMP - deployed by deploy-amp.sh}"
CT_START="${CT_START:-1}"                    # start the CT at the end (1/0)

# "dhcp"  -> ip=dhcp
# static  -> "10.0.0.50/24,gw=10.0.0.1"
CT_IP="${CT_IP:-dhcp}"
CT_BRIDGE="${CT_BRIDGE:-vmbr0}"
CT_DNS="${CT_DNS:-1.1.1.1}"
CT_ROOT_PW="${CT_ROOT_PW:-}"                 # optional root password in the CT

CT_FEATURES="${CT_FEATURES:-}"               # default: nesting=1 (+keyctl=1 for Docker)
CT_MPOINTS="${CT_MPOINTS:-}"                 # space separated mount points, e.g.
                                             # "local-lvm:32,mp=/data local-lvm:16,mp=/backup"
CT_CONFIG_EXTRA="${CT_CONFIG_EXTRA:-}"       # raw lines appended to /etc/pve/lxc/<id>.conf
CT_PACKAGES="${CT_PACKAGES:-}"               # extra apt packages installed inside the CT

# ----------------------------------------------------------------------------
#  SSH access to the container
# ----------------------------------------------------------------------------
CT_SSH_ENABLE="${CT_SSH_ENABLE:-y}"          # y = install & configure openssh-server
CT_SSH_PUBKEY="${CT_SSH_PUBKEY:-}"           # raw public key string (wins over CT_SSH_KEY)
CT_SSH_KEY="${CT_SSH_KEY:-}"                 # path to a public key file
                                             # (auto-detects ~/.ssh/id_ed25519.pub / id_rsa.pub)
CT_SSH_PORT="${CT_SSH_PORT:-22}"
CT_SSH_USER="${CT_SSH_USER:-}"               # optional non-root user with sudo + your key

# ----------------------------------------------------------------------------
#  AMP settings
# ----------------------------------------------------------------------------
AMP_PORT="${AMP_PORT:-8086}"                 # default ADS panel port set by GetAMP
AMP_ADMIN_USER="${AMP_ADMIN_USER:-admin}"
AMP_ADMIN_PASS="${AMP_ADMIN_PASS:-}"         # generated if empty
AMP_SYS_PASS="${AMP_SYS_PASS:-}"             # password of the 'amp' Linux user
AMP_INSTALL_JAVA="${AMP_INSTALL_JAVA:-y}"    # Java for Minecraft instances
AMP_INSTALL_SRCDSLIBS="${AMP_INSTALL_SRCDSLIBS:-y}" # 32-bit libs for SteamCMD
AMP_USE_DOCKER="${AMP_USE_DOCKER:-y}"        # y = Docker in the CT + containerised
                                             #     AMP instances
AMP_HTTPS="${AMP_HTTPS:-n}"                  # y = nginx + Let's Encrypt (needs DNS)
AMP_EXT_HOSTNAME="${AMP_EXT_HOSTNAME:-}"     # domain, required when AMP_HTTPS=y
AMP_EMAIL="${AMP_EMAIL:-}"                   # Let's Encrypt e-mail (optional)
AMP_LICENCE="${AMP_LICENCE:-}"               # optional, activated after install

# ----------------------------------------------------------------------------
#  Helpers
# ----------------------------------------------------------------------------
log()  { printf '\033[1;34m[deploy-amp]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[deploy-amp] WARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[deploy-amp] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
gen_pw(){ openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-20; }

# ----------------------------------------------------------------------------
#  Pre-flight checks
# ----------------------------------------------------------------------------
[[ ${EUID} -eq 0 ]] || die "Run this script as root on the Proxmox VE host."
command -v pct   >/dev/null 2>&1 || die "pct not found - this is not a Proxmox VE host."
command -v pveam >/dev/null 2>&1 || die "pveam not found - this is not a Proxmox VE host."

if pct status "$CTID" >/dev/null 2>&1; then
  die "CT $CTID already exists. Choose another CTID, e.g.:  CTID=111 $0"
fi

[[ -n "$AMP_ADMIN_PASS" ]] || AMP_ADMIN_PASS="$(gen_pw)"
[[ -n "$AMP_SYS_PASS"   ]] || AMP_SYS_PASS="$(gen_pw)"

if [[ "$AMP_HTTPS" == "y" && -z "$AMP_EXT_HOSTNAME" ]]; then
  die "AMP_HTTPS=y needs AMP_EXT_HOSTNAME to be set (a public DNS name)."
fi

# --- SSH public key: explicit string > file > auto-detect --------------------
if [[ "$CT_SSH_ENABLE" == "y" ]]; then
  if [[ -z "$CT_SSH_PUBKEY" && -n "$CT_SSH_KEY" ]]; then
    [[ -r "$CT_SSH_KEY" ]] || die "CT_SSH_KEY='$CT_SSH_KEY' is not readable."
    CT_SSH_PUBKEY="$(head -n1 "$CT_SSH_KEY")"
  fi
  if [[ -z "$CT_SSH_PUBKEY" ]]; then
    for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub" \
             "/root/.ssh/id_ed25519.pub" "/root/.ssh/id_rsa.pub"; do
      [[ -r "$k" ]] && { CT_SSH_PUBKEY="$(head -n1 "$k")"; log "Using SSH key from $k"; break; }
    done
  fi
  if [[ -z "$CT_SSH_PUBKEY" ]]; then
    warn "No SSH public key found - SSH will allow password login instead."
  fi
fi

# ----------------------------------------------------------------------------
#  Template
# ----------------------------------------------------------------------------
if [[ -n "$CT_TEMPLATE" ]]; then
  TEMPLATE="$CT_TEMPLATE"
  log "Using template override: ${TEMPLATE}"
else
  log "Looking up a Debian ${DEBIAN_MAJOR} LXC template ..."
  pveam update >/dev/null 2>&1 || true

  TEMPLATE="$(pveam available --section system 2>/dev/null \
              | awk '{print $2}' \
              | grep -E "^debian-${DEBIAN_MAJOR}-standard_.*_${CT_ARCH}" \
              | sort -V | tail -n1 || true)"
  [[ -n "$TEMPLATE" ]] || die "No debian-${DEBIAN_MAJOR} (${CT_ARCH}) template available. Try: pveam update"
fi

if ! pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
  log "Downloading ${TEMPLATE} to storage '${TEMPLATE_STORAGE}' ..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
else
  log "Template ${TEMPLATE} already present."
fi

# ----------------------------------------------------------------------------
#  Container
# ----------------------------------------------------------------------------
if [[ -z "$CT_FEATURES" ]]; then
  if [[ "$AMP_USE_DOCKER" == "y" ]]; then
    # keyctl is needed for Docker inside an unprivileged Proxmox LXC
    CT_FEATURES="nesting=1,keyctl=1"
  else
    CT_FEATURES="nesting=1"
  fi
fi

if [[ "$CT_IP" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${CT_BRIDGE},ip=dhcp,type=veth"
else
  NET0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},type=veth"
fi

CREATE_ARGS=(
  --hostname "$CT_HOSTNAME"
  --ostype debian
  --arch "$CT_ARCH"
  --unprivileged "$CT_UNPRIVILEGED"
  --features "$CT_FEATURES"
  --cores "$CT_CORES"
  --memory "$CT_MEMORY"
  --swap "$CT_SWAP"
  --rootfs "${CT_STORAGE}:${CT_DISK}"
  --net0 "$NET0"
  --nameserver "$CT_DNS"
  --description "$CT_DESCRIPTION"
  --onboot "$CT_ONBOOT"
  --protection "$CT_PROTECTION"
  --tags "$CT_TAGS"
  --start 0
)
[[ -n "$CT_POOL"    ]] && CREATE_ARGS+=( --pool "$CT_POOL" )
[[ -n "$CT_ROOT_PW" ]] && CREATE_ARGS+=( --password "$CT_ROOT_PW" )

log "Creating CT ${CTID} (${CT_HOSTNAME}) ..."
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" "${CREATE_ARGS[@]}"

# --- extra mount points ------------------------------------------------------
if [[ -n "$CT_MPOINTS" ]]; then
  mp_idx=0
  for mp in $CT_MPOINTS; do
    log "Adding mount point mp${mp_idx}: ${mp}"
    pct set "$CTID" "-mp${mp_idx}" "$mp"
    mp_idx=$((mp_idx + 1))
  done
fi

# --- raw LXC config lines ----------------------------------------------------
if [[ -n "$CT_CONFIG_EXTRA" ]]; then
  log "Appending custom LXC config to /etc/pve/lxc/${CTID}.conf ..."
  {
    printf '\n# --- deploy-amp.sh custom config ---\n'
    printf '%s\n' "$CT_CONFIG_EXTRA"
  } >> "/etc/pve/lxc/${CTID}.conf"
fi

if [[ "$CT_START" == "1" ]]; then
  log "Starting CT ${CTID} ..."
  pct start "$CTID"
fi

log "Waiting for network inside the container ..."
for i in $(seq 1 60); do
  if pct exec "$CTID" -- bash -c 'timeout 2 bash -c "</dev/tcp/deb.debian.org/80"' >/dev/null 2>&1; then
    break
  fi
  sleep 2
  [[ $i -eq 60 ]] && die "CT ${CTID} has no outbound network - check bridge/IP settings."
done

# ----------------------------------------------------------------------------
#  Files pushed into the container
# ----------------------------------------------------------------------------
VARS_FILE="$(mktemp /tmp/amp-vars.XXXXXX.sh)"
INNER="$(mktemp /tmp/amp-inner.XXXXXX.sh)"
trap 'rm -f "$VARS_FILE" "$INNER"' EXIT

{
  printf 'export USE_ANSWERS=y\n'
  printf 'export ANSWER_AMPUSER=%q\n'           "$AMP_ADMIN_USER"
  printf 'export ANSWER_AMPPASS=%q\n'           "$AMP_ADMIN_PASS"
  printf 'export ANSWER_SYSPASSWORD=%q\n'       "$AMP_SYS_PASS"
  printf 'export ANSWER_INSTALLJAVA=%q\n'       "$AMP_INSTALL_JAVA"
  printf 'export ANSWER_INSTALLSRCDSLIBS=%q\n'  "$AMP_INSTALL_SRCDSLIBS"
  printf 'export ANSWER_INSTALLDOCKER=%q\n'     "$AMP_USE_DOCKER"
  printf 'export ANSWER_HTTPS=%q\n'             "$AMP_HTTPS"
  printf 'export CT_PACKAGES=%q\n'              "$CT_PACKAGES"
  printf 'export CT_SSH_ENABLE=%q\n'            "$CT_SSH_ENABLE"
  printf 'export CT_SSH_PUBKEY=%q\n'            "$CT_SSH_PUBKEY"
  printf 'export CT_SSH_PORT=%q\n'              "$CT_SSH_PORT"
  printf 'export CT_SSH_USER=%q\n'              "$CT_SSH_USER"
  [[ -n "$AMP_EXT_HOSTNAME" ]] && printf 'export EXT_HOSTNAME=%q\n'   "$AMP_EXT_HOSTNAME"
  [[ -n "$AMP_EMAIL"        ]] && printf 'export ANSWER_EMAIL=%q\n'   "$AMP_EMAIL"
} > "$VARS_FILE"

cat > "$INNER" <<'INSTALLER_EOF'
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
. /root/amp-vars.sh

step() { printf '\033[1;34m[CT]\033[0m %s\n' "$*"; }

# --- packages ----------------------------------------------------------------
step "Installing base packages ..."
apt-get update -qq
PKGS="curl ca-certificates gnupg"
[[ -n "${CT_PACKAGES:-}" ]] && PKGS="$PKGS $CT_PACKAGES"
[[ "$CT_SSH_ENABLE" == "y" ]] && PKGS="$PKGS openssh-server"
[[ -n "${CT_SSH_USER:-}" && "$CT_SSH_USER" != "root" ]] && PKGS="$PKGS sudo"
# shellcheck disable=SC2086
apt-get install -y -qq $PKGS

# --- SSH access --------------------------------------------------------------
if [[ "$CT_SSH_ENABLE" == "y" ]]; then
  step "Configuring SSH ..."
  install -d -m 700 /root/.ssh
  if [[ -n "${CT_SSH_PUBKEY:-}" ]]; then
    touch /root/.ssh/authorized_keys
    grep -qxF "$CT_SSH_PUBKEY" /root/.ssh/authorized_keys || echo "$CT_SSH_PUBKEY" >> /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
  fi

  mkdir -p /etc/ssh/sshd_config.d
  {
    echo "Port ${CT_SSH_PORT}"
    echo "PermitRootLogin yes"
    echo "PubkeyAuthentication yes"
    if [[ -n "${CT_SSH_PUBKEY:-}" ]]; then
      echo "PasswordAuthentication no"
    else
      echo "PasswordAuthentication yes"
    fi
  } > /etc/ssh/sshd_config.d/10-amp-deploy.conf

  if [[ -n "${CT_SSH_USER:-}" && "$CT_SSH_USER" != "root" ]]; then
    step "Creating user ${CT_SSH_USER} ..."
    id "$CT_SSH_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo "$CT_SSH_USER"
    install -d -m 700 -o "$CT_SSH_USER" -g "$CT_SSH_USER" "/home/${CT_SSH_USER}/.ssh"
    if [[ -n "${CT_SSH_PUBKEY:-}" ]]; then
      echo "$CT_SSH_PUBKEY" > "/home/${CT_SSH_USER}/.ssh/authorized_keys"
      chown "$CT_SSH_USER:$CT_SSH_USER" "/home/${CT_SSH_USER}/.ssh/authorized_keys"
      chmod 600 "/home/${CT_SSH_USER}/.ssh/authorized_keys"
    fi
    echo "${CT_SSH_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-${CT_SSH_USER}"
    chmod 440 "/etc/sudoers.d/90-${CT_SSH_USER}"
  fi

  systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true
  systemctl restart ssh 2>/dev/null || systemctl restart sshd
  step "SSH listening on port ${CT_SSH_PORT}"
fi

# --- AMP ---------------------------------------------------------------------
step "Running the official CubeCoders GetAMP installer (unattended) ..."
bash <(curl -fsSL https://getamp.sh)

step "AMP installation finished."
INSTALLER_EOF

log "Pushing configuration and installer into CT ${CTID} ..."
pct push "$CTID" "$VARS_FILE" /root/amp-vars.sh --perm 0600
pct push "$CTID" "$INNER"     /root/amp-install.sh --perm 0700

# ----------------------------------------------------------------------------
#  Install AMP inside the container
# ----------------------------------------------------------------------------
log "Installing AMP inside CT ${CTID} - this takes several minutes ..."
pct exec "$CTID" -- bash /root/amp-install.sh

# ----------------------------------------------------------------------------
#  Optional licence activation
# ----------------------------------------------------------------------------
if [[ -n "$AMP_LICENCE" ]]; then
  log "Activating AMP licence on ADS01 ..."
  pct exec "$CTID" -- su -l amp -c "ampinstmgr stop ADS01"           || true
  pct exec "$CTID" -- su -l amp -c "ampinstmgr reactivate ADS01 '${AMP_LICENCE}'" || \
    log "Licence activation failed - enter the key in the AMP web UI instead."
  pct exec "$CTID" -- su -l amp -c "ampinstmgr start ADS01"          || true
fi

# ----------------------------------------------------------------------------
#  Wait for the AMP panel
# ----------------------------------------------------------------------------
log "Waiting for the AMP web panel on port ${AMP_PORT} ..."
PANEL_UP=no
for i in $(seq 1 60); do
  if pct exec "$CTID" -- bash -c "timeout 2 bash -c '</dev/tcp/127.0.0.1/${AMP_PORT}'" >/dev/null 2>&1; then
    PANEL_UP=yes
    break
  fi
  sleep 2
done

CT_ADDR="$(pct exec "$CTID" -- bash -c \
  "ip -4 -o addr show dev eth0 2>/dev/null | awk '{print \$4}' | cut -d/ -f1 | head -n1" 2>/dev/null || true)"

# ----------------------------------------------------------------------------
#  Summary
# ----------------------------------------------------------------------------
echo
echo "==========================================================================="
echo " CubeCoders AMP deployment finished"
echo "==========================================================================="
echo " Container       : CT ${CTID} (${CT_HOSTNAME})   -  pct enter ${CTID}"
echo " Address         : ${CT_ADDR:-<check 'pct exec ${CTID} -- ip -4 addr'>}"
echo " Web panel       : http://${CT_ADDR:-<CT-IP>}:${AMP_PORT}"
echo " Panel login     : ${AMP_ADMIN_USER} / ${AMP_ADMIN_PASS}"
echo " 'amp' user pass : ${AMP_SYS_PASS}"
echo " SSH             : ${CT_SSH_ENABLE}  (port ${CT_SSH_PORT}, user ${CT_SSH_USER:-root})"
echo " Docker in CT    : ${AMP_USE_DOCKER}  (AMP instances run as containers)"
echo "---------------------------------------------------------------------------"
echo " Next steps:"
echo "   1. Open the web panel in your browser (first visit may take ~1 min)."
echo "   2. Finish the first-run wizard and paste your CubeCoders licence key."
echo "      (AMP installs without a key, but instances need one.)"
echo "   3. Create instances from the ADS 'Instances' page."
echo "   4. If the Proxmox firewall is enabled on the host, allow ${AMP_PORT}/tcp"
echo "      and the game ports you plan to use."
echo "==========================================================================="
[[ "$PANEL_UP" == "yes" ]] || echo " NOTE: port ${AMP_PORT} did not answer yet - give it a minute, or check:"
[[ "$PANEL_UP" == "yes" ]] || echo "       pct exec ${CTID} -- su -l amp -c 'ampinstmgr --ShowInstancesList'"
