# proxmox-amp-deploy

Deploy [CubeCoders AMP](https://cubecoders.com/AMP) inside a Debian LXC container on Proxmox VE with one script.

## What it does

1. Downloads the newest Debian 12 (or 13) LXC template via `pveam` if it isn't cached
2. Creates an unprivileged container with `nesting=1,keyctl=1` (required for Docker-in-LXC)
3. Installs SSH access, extra packages and an optional non-root user inside the container
4. Installs AMP inside the container with the official GetAMP installer in unattended mode (`USE_ANSWERS=y`)
5. Installs Docker inside the CT and configures AMP to create game-server instances as containers
6. Waits for the web panel and prints the URL and generated credentials

## Requirements

- Proxmox VE host (run the script there as `root`)
- A CubeCoders AMP licence — AMP installs without one, but instances will not run until a key is activated

## Usage

Copy the script to the Proxmox host and run it as root:

```bash
scp deploy-amp.sh root@pve:/root/
ssh root@pve 'bash /root/deploy-amp.sh'
```

Or clone and run:

```bash
curl -fsSLO https://raw.githubusercontent.com/bradleyshelley-cloud/proxmox-amp-deploy/main/deploy-amp.sh
bash deploy-amp.sh
```

## Configuration

Every setting is an environment variable with a sensible default. Set them inline or export them before running:

```bash
CTID=110 CT_STORAGE=local-lvm CT_IP=dhcp bash deploy-amp.sh
```

### Container

| Variable | Default | Description |
| --- | --- | --- |
| `CTID` | `110` | Proxmox container ID (must be free) |
| `CT_HOSTNAME` | `amp` | Container hostname |
| `CT_CORES` | `4` | CPU cores |
| `CT_MEMORY` | `4096` | RAM in MiB |
| `CT_SWAP` | `1024` | Swap in MiB |
| `CT_DISK` | `64` | Root disk in GiB |
| `CT_STORAGE` | `local-lvm` | Storage for the root filesystem |
| `TEMPLATE_STORAGE` | `local` | Storage for the LXC template |
| `DEBIAN_MAJOR` | `12` | Debian major version (`12` bookworm, `13` trixie) |
| `CT_TEMPLATE` | *(auto)* | Exact template filename override |
| `CT_ARCH` | `amd64` | Template architecture |
| `CT_UNPRIVILEGED` | `1` | `1` unprivileged, `0` privileged |
| `CT_ONBOOT` | `1` | Start container on host boot |
| `CT_PROTECTION` | `0` | Proxmox protection flag |
| `CT_TAGS` | `amp` | Semicolon-separated tags |
| `CT_POOL` | *(empty)* | Proxmox resource pool |
| `CT_DESCRIPTION` | *(set)* | Container description |
| `CT_START` | `1` | Start the container after creation (needed for the install) |
| `CT_IP` | `dhcp` | `dhcp` or a static CIDR string, e.g. `10.0.0.50/24,gw=10.0.0.1` |
| `CT_BRIDGE` | `vmbr0` | Proxmox network bridge |
| `CT_DNS` | `1.1.1.1` | Nameserver inside the container |
| `CT_ROOT_PW` | *(empty)* | Optional root password in the container |
| `CT_FEATURES` | *(auto)* | Extra LXC features, e.g. `nesting=1,keyctl=1,fuse=1` |
| `CT_MPOINTS` | *(empty)* | Space-separated mount points, e.g. `local-lvm:32,mp=/data local-lvm:16,mp=/backup` |
| `CT_CONFIG_EXTRA` | *(empty)* | Raw lines appended to `/etc/pve/lxc/<id>.conf` |
| `CT_PACKAGES` | *(empty)* | Extra apt packages installed in the container |

### SSH access

| Variable | Default | Description |
| --- | --- | --- |
| `CT_SSH_ENABLE` | `y` | Install and configure `openssh-server` |
| `CT_SSH_PUBKEY` | *(auto)* | Raw public key string |
| `CT_SSH_KEY` | *(auto)* | Path to a public key file |
| `CT_SSH_PORT` | `22` | SSH port |
| `CT_SSH_USER` | *(empty)* | Optional non-root user, added to `sudo` and given the key |

If no key is provided, the script looks for `~/.ssh/id_ed25519.pub` and `~/.ssh/id_rsa.pub`; with no key at all SSH allows password login.

### AMP

| Variable | Default | Description |
| --- | --- | --- |
| `AMP_PORT` | `8086` | ADS panel port |
| `AMP_ADMIN_USER` | `admin` | ADS web panel username |
| `AMP_ADMIN_PASS` | *(generated)* | ADS web panel password |
| `AMP_SYS_PASS` | *(generated)* | Password of the Linux `amp` user |
| `AMP_INSTALL_JAVA` | `y` | Install Java for Minecraft instances |
| `AMP_INSTALL_SRCDSLIBS` | `y` | Install 32-bit C++ libraries for SteamCMD/Source servers |
| `AMP_USE_DOCKER` | `y` | Install Docker in the CT and create container-based instances by default |
| `AMP_HTTPS` | `n` | Set `y` to let GetAMP configure nginx + Let's Encrypt |
| `AMP_EXT_HOSTNAME` | *(empty)* | Public DNS name, required when `AMP_HTTPS=y` |
| `AMP_EMAIL` | *(empty)* | Let's Encrypt notification e-mail |
| `AMP_LICENCE` | *(empty)* | CubeCoders licence key, activated via `ampinstmgr reactivate` after install |

## Example: fully customised container

```bash
CTID=120 \
CT_HOSTNAME=amp-prod \
CT_IP='10.0.20.50/24,gw=10.0.20.1' \
CT_MPOINTS='local-lvm:128,mp=/ampdata local-lvm:32,mp=/backup' \
CT_PACKAGES='vim htop zabbix-agent' \
CT_SSH_USER=admin \
CT_CONFIG_EXTRA='lxc.apparmor.profile: unconfined
lxc.cgroup2.devices.allow: c 226:0 rwm' \
AMP_LICENCE=your-licence-key \
bash deploy-amp.sh
```

## After deployment

1. Open `http://<container-ip>:8086` in a browser
2. Complete the first-run wizard and paste your licence key (or pass it via `AMP_LICENCE`)
3. Create instances from the ADS **Instances** page
4. If the Proxmox firewall is enabled, allow `8086/tcp` plus the game ports you plan to use

## Notes

- AMP is installed using the official GetAMP script: <https://getamp.sh>
- With `AMP_USE_DOCKER=y`, AMP instances are created as Docker containers inside the LXC. If you prefer host-style (bare-metal) instances, run with `AMP_USE_DOCKER=n`.
- Docker inside an unprivileged Proxmox LXC requires `nesting` and `keyctl`; both are set automatically.
- Containerised AMP is community work: the official `cubecoders/amp` image is marked unsupported. This script uses the vendor installer inside the CT rather than that image.
