#!/usr/bin/env bash
# =============================================================================
#  deploy-amp.sh
#
#  Interactive deployment of CubeCoders AMP (https://cubecoders.com/AMP) in a
#  Debian LXC container on Proxmox VE.
#
#  Run on the PROXMOX HOST as root:
#      scp deploy-amp.sh root@pve:/root/
#      ssh root@pve 'bash /root/deploy-amp.sh'
#
#  Every setting is asked for on the shell. Press Enter to accept the value in
#  [brackets]. Any CT_* / AMP_* variable already exported in the environment
#  becomes the default for its question.
#
#  What it does
#    1. Picks the newest Debian 12 (or 13) LXC template, downloads it if needed
#    2. Creates an unprivileged LXC container (nesting + keyctl enabled)
#    3. Installs SSH access, extra packages and an optional non-root user
#    4. Installs AMP with the official GetAMP installer in unattended mode
#    5. Optionally installs Docker inside the CT for containerised instances
#    6. Waits until the AMP web panel answers and prints the access details
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
#  Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1;34m[deploy-amp]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[deploy-amp] WARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[deploy-amp] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
gen_pw(){ openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-20; }
section(){ printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# ask VAR "prompt" [default]
ask() {
  local __var="$1" __prompt="$2" __def="${3-}" __ans=""
  [[ -n "$__def" ]] && __prompt="${__prompt} [${__def}]"
  read -r -p "  ${__prompt}: " __ans || true
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

# ask_yn VAR "prompt" [default y|n]
ask_yn() {
  local __var="$1" __prompt="$2" __def="${3:-n}" __ans=""
  while :; do
    read -r -p "  ${__prompt} (y/n) [${__def}]: " __ans || true
    __ans="${__ans:-$__def}"
    case "${__ans,,}" in
      y|yes) printf -v "$__var" 'y'; return 0 ;;
      n|no)  printf -v "$__var" 'n'; return 0 ;;
      *) echo "  Please answer y or n." ;;
    esac
  done
}

# ask_secret VAR "prompt" [default]   (input hidden, Enter accepts default)
ask_secret() {
  local __var="$1" __prompt="$2" __def="${3-}" __ans=""
  read -r -s -p "  ${__prompt} (blank = ${__def:+default}${__def:-generated}): " __ans || true
  echo
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

# ---------------------------------------------------------------------------
#  Pre-flight: must be the Proxmox host, root
# ---------------------------------------------------------------------------
[[ ${EUID} -eq 0 ]] || die "Run this script as root on the Proxmox VE host."
command -v pct   >/dev/null 2>&1 || die "pct not found - this is not a Proxmox VE host."
command -v pveam >/dev/null 2>&1 || die "pveam not found - this is not a Proxmox VE host."

# ---------------------------------------------------------------------------
#  Host discovery (used for defaults / validation)
# ---------------------------------------------------------------------------
mapfile -t ROOTDIR_STORES < <(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 {print $1}')
mapfile -t TMPL_STORES    < <(pvesm status -content vztmpl  2>/dev/null | awk 'NR>1 {print $1}')
mapfile -t BRIDGES        < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^vmbr' || true)

DEFAULT_CTID=110
while pct status "$DEFAULT_CTID" >/dev/null 2>&1; do DEFAULT_CTID=$((DEFAULT_CTID + 1)); done

DEFAULT_STORAGE="${ROOTDIR_STORES[0]:-local-lvm}"
DEFAULT_TMPL_STORAGE="${TMPL_STORES[0]:-local}"
DEFAULT_BRIDGE="${BRIDGES[0]:-vmbr0}"

printf '\n'
printf '===========================================================================\n'
printf ' CubeCoders AMP - interactive Proxmox LXC deployment\n'
printf '===========================================================================\n'
printf ' Press Enter to accept the value in [brackets].\n'
printf ' Available rootdir storages : %s\n' "${ROOTDIR_STORES[*]:-none}"
printf ' Available template storages: %s\n' "${TMPL_STORES[*]:-none}"
printf ' Available bridges          : %s\n' "${BRIDGES[*]:-none}"
printf '===========================================================================\n'

# ---------------------------------------------------------------------------
#  1. Container identity
# ---------------------------------------------------------------------------
section "1/7  Container identity"

while :; do
  ask CTID "Container ID" "${CTID:-$DEFAULT_CTID}"
  [[ "$CTID" =~ ^[0-9]+$ ]] || { echo "  Must be a number."; continue; }
  if pct status "$CTID" >/dev/null 2>&1; then echo "  CT $CTID already exists."; continue; fi
  break
done

ask CT_HOSTNAME "Hostname"        "${CT_HOSTNAME:-amp}"
ask CT_DESCRIPTION "Description"  "${CT_DESCRIPTION:-CubeCoders AMP - deployed by deploy-amp.sh}"
ask CT_TAGS "Tags (semicolon separated)" "${CT_TAGS:-amp}"
ask CT_POOL "Resource pool (blank = none)" "${CT_POOL:-}"

# ---------------------------------------------------------------------------
#  2. Resources
# ---------------------------------------------------------------------------
section "2/7  Resources"

ask CT_CORES  "CPU cores"        "${CT_CORES:-4}"
ask CT_MEMORY "RAM in MiB"       "${CT_MEMORY:-4096}"
ask CT_SWAP   "Swap in MiB"      "${CT_SWAP:-1024}"
ask CT_DISK   "Root disk in GiB" "${CT_DISK:-64}"
ask CT_STORAGE "Root storage"    "${CT_STORAGE:-$DEFAULT_STORAGE}"
ask TEMPLATE_STORAGE "Template storage" "${TEMPLATE_STORAGE:-$DEFAULT_TMPL_STORAGE}"
ask DEBIAN_MAJOR "Debian major version (12 = bookworm, 13 = trixie)" "${DEBIAN_MAJOR:-12}"
ask CT_TEMPLATE "Exact template filename override (blank = auto)" "${CT_TEMPLATE:-}"
ask CT_ARCH "Architecture"       "${CT_ARCH:-amd64}"

# validate storage choices
for s in "$CT_STORAGE" "$TEMPLATE_STORAGE"; do
  pvesm status -content rootdir,vztmpl 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$s" \
    || warn "Storage '${s}' not found in pvesm status - continuing, pct may fail."
done

# ---------------------------------------------------------------------------
#  3. Container options
# ---------------------------------------------------------------------------
section "3/7  Container options"

ask_yn CT_UNPRIVILEGED_YN "Unprivileged container" "${CT_UNPRIVILEGED_YN:-y}"
if [[ "$CT_UNPRIVILEGED_YN" == "y" ]]; then CT_UNPRIVILEGED=1; else CT_UNPRIVILEGED=0; fi

ask_yn CT_ONBOOT_YN "Start container on host boot" "${CT_ONBOOT_YN:-y}"
[[ "$CT_ONBOOT_YN" == "y" ]] && CT_ONBOOT=1 || CT_ONBOOT=0

ask_yn CT_PROTECTION_YN "Enable Proxmox protection flag (blocks destroy)" "${CT_PROTECTION_YN:-n}"
[[ "$CT_PROTECTION_YN" == "y" ]] && CT_PROTECTION=1 || CT_PROTECTION=0

ask CT_FEATURES "LXC features (blank = auto: nesting=1 + keyctl=1 when Docker)" "${CT_FEATURES:-}"

# ---------------------------------------------------------------------------
#  4. Network
# ---------------------------------------------------------------------------
section "4/7  Network"

while :; do
  ask CT_IP_MODE "IP mode: dhcp or static" "${CT_IP_MODE:-dhcp}"
  case "${CT_IP_MODE,,}" in
    dhcp)   CT_IP="dhcp"; break ;;
    static)
      ask CT_IP_STATIC "Static IP as CIDR,gw (e.g. 10.0.0.50/24,gw=10.0.0.1)" "${CT_IP_STATIC:-}"
      [[ -n "$CT_IP_STATIC" ]] || { echo "  A static address is required."; continue; }
      CT_IP="$CT_IP_STATIC"; break ;;
    *) echo "  Answer 'dhcp' or 'static'." ;;
  esac
done

ask CT_BRIDGE "Network bridge"  "${CT_BRIDGE:-$DEFAULT_BRIDGE}"
ask CT_DNS    "Nameserver"     "${CT_DNS:-1.1.1.1}"
ask_secret CT_ROOT_PW "Root password inside the container (blank = none, key-only SSH)" "${CT_ROOT_PW:-}"

# ---------------------------------------------------------------------------
#  5. Extra LXC configuration
# ---------------------------------------------------------------------------
section "5/7  Extra LXC configuration"

echo "  Extra mount points - one per line, blank to finish."
echo "  Example: local-lvm:128,mp=/ampdata"
CT_MPOINTS=""
while :; do
  read -r -p "  mount point: " _mp || true
  [[ -z "$_mp" ]] && break
  CT_MPOINTS+="${CT_MPOINTS:+ }$_mp"
done

echo "  Raw lines for /etc/pve/lxc/${CTID}.conf - one per line, blank to finish."
echo "  Example: lxc.apparmor.profile: unconfined"
CT_CONFIG_EXTRA=""
while :; do
  read -r -p "  config line: " _ln || true
  [[ -z "$_ln" ]] && break
  CT_CONFIG_EXTRA+="${CT_CONFIG_EXTRA:+$'\n'}$_ln"
done

ask CT_PACKAGES "Extra apt packages to install in the CT (space separated)" "${CT_PACKAGES:-}"

# ---------------------------------------------------------------------------
#  6. SSH access
# ---------------------------------------------------------------------------
section "6/7  SSH access to the container"

ask_yn CT_SSH_ENABLE "Install and configure SSH" "${CT_SSH_ENABLE:-y}"

CT_SSH_PUBKEY="${CT_SSH_PUBKEY:-}"
CT_SSH_PORT="${CT_SSH_PORT:-22}"
CT_SSH_USER="${CT_SSH_USER:-}"

if [[ "$CT_SSH_ENABLE" == "y" ]]; then
  if [[ -z "$CT_SSH_PUBKEY" ]]; then
    for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub" \
             "/root/.ssh/id_ed25519.pub" "/root/.ssh/id_rsa.pub"; do
      [[ -r "$k" ]] && { CT_SSH_PUBKEY="$(head -n1 "$k")"; break; }
    done
  fi
  ask CT_SSH_PUBKEY "SSH public key for root (blank = password login)" "$CT_SSH_PUBKEY"
  ask CT_SSH_PORT   "SSH port" "${CT_SSH_PORT}"
  ask CT_SSH_USER   "Non-root sudo user (blank = none)" "${CT_SSH_USER}"
fi

# ---------------------------------------------------------------------------
#  7. AMP
# ---------------------------------------------------------------------------
section "7/7  CubeCoders AMP"

ask AMP_PORT "Web panel port" "${AMP_PORT:-8086}"
ask AMP_ADMIN_USER "Panel admin username" "${AMP_ADMIN_USER:-admin}"
ask_secret AMP_ADMIN_PASS "Panel admin password" "${AMP_ADMIN_PASS:-$(gen_pw)}"
ask_secret AMP_SYS_PASS   "Password of the 'amp' Linux user" "${AMP_SYS_PASS:-$(gen_pw)}"

ask_yn AMP_INSTALL_JAVA_YN "Install Java (Minecraft instances)" "${AMP_INSTALL_JAVA_YN:-y}"
[[ "$AMP_INSTALL_JAVA_YN" == "y" ]] && AMP_INSTALL_JAVA=y || AMP_INSTALL_JAVA=n

ask_yn AMP_INSTALL_SRCDSLIBS_YN "Install 32-bit libraries for SteamCMD/Source servers" "${AMP_INSTALL_SRCDSLIBS_YN:-y}"
[[ "$AMP_INSTALL_SRCDSLIBS_YN" == "y" ]] && AMP_INSTALL_SRCDSLIBS=y || AMP_INSTALL_SRCDSLIBS=n

ask_yn AMP_USE_DOCKER_YN "Install Docker in the CT and run AMP instances as containers" "${AMP_USE_DOCKER_YN:-y}"
[[ "$AMP_USE_DOCKER_YN" == "y" ]] && AMP_USE_DOCKER=y || AMP_USE_DOCKER=n

ask_yn AMP_HTTPS_YN "Configure nginx + Let's Encrypt HTTPS" "${AMP_HTTPS_YN:-n}"
[[ "$AMP_HTTPS_YN" == "y" ]] && AMP_HTTPS=y || AMP_HTTPS=n

AMP_EXT_HOSTNAME="${AMP_EXT_HOSTNAME:-}"
AMP_EMAIL="${AMP_EMAIL:-}"
if [[ "$AMP_HTTPS" == "y" ]]; then
  while [[ -z "$AMP_EXT_HOSTNAME" ]]; do
    ask AMP_EXT_HOSTNAME "Public DNS name for the panel" "$AMP_EXT_HOSTNAME"
  done
  ask AMP_EMAIL "Let's Encrypt e-mail (optional)" "$AMP_EMAIL"
fi

ask AMP_LICENCE "CubeCoders licence key (blank = activate later in the web UI)" "${AMP_LICENCE:-}"

# ---------------------------------------------------------------------------
#  Summary / confirmation
# ---------------------------------------------------------------------------
if [[ -z "$CT_FEATURES" ]]; then
  if [[ "$AMP_USE_DOCKER" == "y" ]]; then CT_FEATURES="nesting=1,keyctl=1"; else CT_FEATURES="nesting=1"; fi
fi

echo
echo "==========================================================================="
echo " Summary"
echo "==========================================================================="
printf ' Container     : CT %s (%s)  %s\n' "$CTID" "$CT_HOSTNAME" \
       "$([[ "$CT_UNPRIVILEGED" == 1 ]] && echo unprivileged || echo privileged)"
printf ' Resources     : %s cores, %s MiB RAM, %s MiB swap, %s GiB disk on %s\n' \
       "$CT_CORES" "$CT_MEMORY" "$CT_SWAP" "$CT_DISK" "$CT_STORAGE"
printf ' Template      : Debian %s %s%s\n' "$DEBIAN_MAJOR" "$CT_ARCH" \
       "${CT_TEMPLATE:+ ($CT_TEMPLATE)}"
printf ' Features      : %s\n' "$CT_FEATURES"
printf ' Network       : %s on %s, DNS %s\n' "$CT_IP" "$CT_BRIDGE" "$CT_DNS"
printf ' Tags / pool   : %s / %s\n' "$CT_TAGS" "${CT_POOL:-none}"
printf ' Mount points  : %s\n' "${CT_MPOINTS:-none}"
printf ' Extra config  : %s\n' "${CT_CONFIG_EXTRA:+set (${#CT_CONFIG_EXTRA} chars)}${CT_CONFIG_EXTRA:-none}"
printf ' Extra packages: %s\n' "${CT_PACKAGES:-none}"
printf ' SSH           : %s, port %s, user %s, key %s\n' "$CT_SSH_ENABLE" "$CT_SSH_PORT" \
       "${CT_SSH_USER:-root}" "$([[ -n "$CT_SSH_PUBKEY" ]] && echo yes || echo no)"
printf ' AMP           : panel port %s, admin %s, docker %s, https %s, licence %s\n' \
       "$AMP_PORT" "$AMP_ADMIN_USER" "$AMP_USE_DOCKER" "$AMP_HTTPS" \
       "$([[ -n "$AMP_LICENCE" ]] && echo yes || echo no)"
echo "==========================================================================="

ask_yn PROCEED "Create this container and install AMP" "y"
[[ "$PROCEED" == "y" ]] || die "Aborted by user - nothing was changed."

# ---------------------------------------------------------------------------
#  Template
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
#  Container creation
# ---------------------------------------------------------------------------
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

log "Starting CT ${CTID} ..."
pct start "$CTID"

log "Waiting for network inside the container ..."
for i in $(seq 1 60); do
  if pct exec "$CTID" -- bash -c 'timeout 2 bash -c "</dev/tcp/deb.debian.org/80"' >/dev/null 2>&1; then
    break
  fi
  sleep 2
  [[ $i -eq 60 ]] && die "CT ${CTID} has no outbound network - check bridge/IP settings."
done

# ---------------------------------------------------------------------------
#  Files pushed into the container
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
#  Install AMP inside the container
# ---------------------------------------------------------------------------
log "Installing AMP inside CT ${CTID} - this takes several minutes ..."
pct exec "$CTID" -- bash /root/amp-install.sh

# ---------------------------------------------------------------------------
#  Optional licence activation
# ---------------------------------------------------------------------------
if [[ -n "$AMP_LICENCE" ]]; then
  log "Activating AMP licence on ADS01 ..."
  pct exec "$CTID" -- su -l amp -c "ampinstmgr stop ADS01"           || true
  pct exec "$CTID" -- su -l amp -c "ampinstmgr reactivate ADS01 '${AMP_LICENCE}'" || \
    log "Licence activation failed - enter the key in the AMP web UI instead."
  pct exec "$CTID" -- su -l amp -c "ampinstmgr start ADS01"          || true
fi

# ---------------------------------------------------------------------------
#  Wait for the AMP panel
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
#  Summary
# ---------------------------------------------------------------------------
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
