# proxmox-amp-deploy

Deploy [CubeCoders AMP](https://cubecoders.com/AMP) inside a Debian LXC container on Proxmox VE in one interactive script.

## What it does

1. Asks for every container and AMP setting on the Proxmox shell (Enter accepts the `[default]`)
2. Downloads the newest Debian 12 (or 13) LXC template via `pveam` if it isn't cached
3. Creates an unprivileged container with `nesting=1,keyctl=1` (required for Docker-in-LXC)
4. Installs SSH access, extra packages and an optional non-root user inside the container
5. Installs AMP with the official GetAMP installer in unattended mode (`USE_ANSWERS=y`)
6. Optionally installs Docker in the CT for containerised game-server instances
7. Waits for the web panel and prints the URL and generated credentials

## Requirements

- Proxmox VE host (run the script there as `root`)
- A CubeCoders AMP licence — AMP installs without one, but instances will not run until a key is activated

## Usage

Copy the script to the Proxmox host and run it as root:

```bash
scp deploy-amp.sh root@pve:/root/
ssh -t root@pve 'bash /root/deploy-amp.sh'
```

(`ssh -t` gives you a TTY so the prompts work.)

Or clone and run:

```bash
curl -fsSLO https://raw.githubusercontent.com/bradleyshelley-cloud/proxmox-amp-deploy/main/deploy-amp.sh
bash deploy-amp.sh
```

The script reads every answer from the terminal. It shows the storage pools, template storages and bridges it can see on the host to help you pick. At the end it prints a summary and asks for confirmation before creating anything.

## Questions asked

### Container identity

| Prompt | Default |
| --- | --- |
| Container ID | next free ID starting at 110 |
| Hostname | `amp` |
| Description | `CubeCoders AMP - deployed by deploy-amp.sh` |
| Tags (semicolon separated) | `amp` |
| Resource pool | none |

### Resources

| Prompt | Default |
| --- | --- |
| CPU cores | `4` |
| RAM in MiB | `4096` |
| Swap in MiB | `1024` |
| Root disk in GiB | `64` |
| Root storage | first rootdir storage on the host |
| Template storage | first vztmpl storage on the host |
| Debian major version | `12` (bookworm; `13` = trixie) |
| Exact template filename override | auto (newest) |
| Architecture | `amd64` |

### Container options

| Prompt | Default |
| --- | --- |
| Unprivileged container | yes |
| Start container on host boot | yes |
| Proxmox protection flag | no |
| LXC features | auto: `nesting=1,keyctl=1` with Docker, else `nesting=1` |

### Network

| Prompt | Default |
| --- | --- |
| IP mode | `dhcp` or `static` (static: `10.0.0.50/24,gw=10.0.0.1`) |
| Network bridge | first `vmbr*` on the host |
| Nameserver | `1.1.1.1` |
| Root password inside the container | none |

### Extra LXC configuration

- **Mount points** — entered one per line (blank line ends), e.g. `local-lvm:128,mp=/ampdata`
- **Raw config lines** — appended to `/etc/pve/lxc/<id>.conf`, one per line, e.g. `lxc.apparmor.profile: unconfined`
- **Extra apt packages** — space separated

### SSH access

| Prompt | Default |
| --- | --- |
| Install and configure SSH | yes |
| SSH public key for root | auto-detected from `/root/.ssh/*.pub`; blank = password login |
| SSH port | `22` |
| Non-root sudo user | none |

### AMP

| Prompt | Default |
| --- | --- |
| Web panel port | `8086` |
| Panel admin username | `admin` |
| Panel admin password | hidden input, generated if blank |
| `amp` Linux user password | hidden input, generated if blank |
| Install Java | yes |
| Install 32-bit SteamCMD libraries | yes |
| Install Docker and run instances as containers | yes |
| Configure HTTPS (nginx + Let's Encrypt) | no (asks for DNS name if yes) |
| CubeCoders licence key | blank = activate later in the web UI |

## Non-interactive use

Every prompt falls back to an environment variable, so you can preset any answer and still get the prompt with your value as the default:

```bash
CTID=120 CT_IP_MODE=static CT_IP_STATIC='10.0.20.50/24,gw=10.0.20.1' \
CT_SSH_USER=admin AMP_LICENCE=your-key \
bash deploy-amp.sh
```

## After deployment

1. Open `http://<container-ip>:8086` in a browser
2. Complete the first-run wizard and paste your licence key (or pass it via `AMP_LICENCE`)
3. Create instances from the ADS **Instances** page
4. If the Proxmox firewall is enabled, allow `8086/tcp` plus the game ports you plan to use

## Notes

- AMP is installed using the official GetAMP script: <https://getamp.sh>
- Docker inside an unprivileged Proxmox LXC requires `nesting` and `keyctl`; both are set automatically.
- Containerised AMP is community work: the official `cubecoders/amp` image is marked unsupported. This script uses the vendor installer inside the CT rather than that image.
- Custom lines in `CT_CONFIG_EXTRA` are appended verbatim to the CT config; an invalid line stops the container from starting. Check with `pct config <id>` if that happens.
