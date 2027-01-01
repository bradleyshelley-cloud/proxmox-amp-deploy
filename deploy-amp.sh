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
#    3. Installs AMP inside it with the official GetAMP installer in
#       unattended mode (USE_ANSWERS=y)
#    4. Optionally installs Docker inside the CT, so AMP creates every game
#       server as a Docker container ("container" instances)
#    5. Waits until the AMP web panel answers on port 8086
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

# "dhcp"  -> ip=dhcp
# static  -> "10.0.0.50/24,gw=10.0.0.1"
CT_IP="${CT_IP:-dhcp}"
CT_BRIDGE="${CT_BRIDGE:-vmbr0}"
CT_DNS="${CT_DNS:-1.1.1.1}"
CT_ROOT_PW="${CT_ROOT_PW:-}"                 # optional root password in the CT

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
die()  { printf '\033[1;31m[deploy-amp] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
sq()   { printf '%q' "$1"; }                 # safe quoting for generated scripts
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

# ----------------------------------------------------------------------------
#  Template
# ----------------------------------------------------------------------------
log "Looking up a Debian ${DEBIAN_MAJOR} LXC template ..."
pveam update >/dev/null 2>&1 || true

TEMPLATE="$(pveam available --section system 2>/dev/null \
            | awk '{print $2}' \
            | grep -E "^debian-${DEBIAN_MAJOR}-standard_" \
            | sort -V | tail -n1 || true)"
[[ -n "$TEMPLATE" ]] || die "No debian-${DEBIAN_MAJOR} template available. Try: pveam update"

if ! pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
  log "Downloading ${TEMPLATE} to storage '${TEMPLATE_STORAGE}' ..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
else
  log "Template ${TEMPLATE} already present."
fi

# ----------------------------------------------------------------------------
#  Container
# ----------------------------------------------------------------------------
FEATURES="nesting=1"
if [[ "$AMP_USE_DOCKER" == "y" ]]; then
  # keyctl is needed for Docker inside an unprivileged Proxmox LXC
  FEATURES="nesting=1,keyctl=1"
fi

if [[ "$CT_IP" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${CT_BRIDGE},ip=dhcp,type=veth"
else
  NET0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},type=veth"
fi

CREATE_ARGS=(
  --hostname "$CT_HOSTNAME"
  --ostype debian
  --unprivileged 1
  --features "$FEATURES"
  --cores "$CT_CORES"
  --memory "$CT_MEMORY"
  --swap "$CT_SWAP"
  --rootfs "${CT_STORAGE}:${CT_DISK}"
  --net0 "$NET0"
  --nameserver "$CT_DNS"
  --description "CubeCoders AMP - deployed by deploy-amp.sh"
  --onboot 1
  --start 0
)
[[ -n "$CT_ROOT_PW" ]] && CREATE_ARGS+=( --password "$CT_ROOT_PW" )

log "Creating CT ${CTID} (${CT_HOSTNAME}) ..."
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" "${CREATE_ARGS[@]}"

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

# ----------------------------------------------------------------------------
#  Inner (in-container) installer script
# ----------------------------------------------------------------------------
INNER="$(mktemp /tmp/amp-inner.XXXXXX.sh)"
trap 'rm -f "$INNER"' EXIT

cat > "$INNER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo ">>> [CT] Updating package lists and installing prerequisites ..."
apt-get update -qq
apt-get install -y -qq curl ca-certificates gnupg

# --- GetAMP unattended-install answers -------------------------------------
# (see CubeCoders "GetAMP Unattended Installations" for the full variable list)
export USE_ANSWERS=y
export ANSWER_AMPUSER=$(sq "$AMP_ADMIN_USER")
export ANSWER_AMPPASS=$(sq "$AMP_ADMIN_PASS")
export ANSWER_SYSPASSWORD=$(sq "$AMP_SYS_PASS")
export ANSWER_INSTALLJAVA=$(sq "$AMP_INSTALL_JAVA")
export ANSWER_INSTALLSRCDSLIBS=$(sq "$AMP_INSTALL_SRCDSLIBS")
export ANSWER_INSTALLDOCKER=$(sq "$AMP_USE_DOCKER")
export ANSWER_HTTPS=$(sq "$AMP_HTTPS")
EOF

if [[ -n "$AMP_EXT_HOSTNAME" ]]; then
  printf 'export EXT_HOSTNAME=%s\n' "$(sq "$AMP_EXT_HOSTNAME")" >> "$INNER"
fi
if [[ -n "$AMP_EMAIL" ]]; then
  printf 'export ANSWER_EMAIL=%s\n' "$(sq "$AMP_EMAIL")" >> "$INNER"
fi

cat >> "$INNER" <<'EOF'

echo ">>> [CT] Running the official CubeCoders GetAMP installer (unattended) ..."
bash <(curl -fsSL https://getamp.sh)

echo ">>> [CT] AMP installation finished."
EOF

log "Pushing installer script into CT ${CTID} ..."
pct push "$CTID" "$INNER" /root/amp-install.sh --perm 0700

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
