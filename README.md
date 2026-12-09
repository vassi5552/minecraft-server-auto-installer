# minecraft-server-auto-installer

A Bash-based installer for Minecraft dedicated servers. Supports Paper, Purpur, Folia, Vanilla, Fabric and Quilt.

Designed to simplify server installation, configuration, updates and backups through an interactive terminal interface or command-line options.

## Features

- **Multiple server types:** Paper, Purpur, Folia, Vanilla, Fabric and Quilt.
- **Interactive interface:** keyboard navigation, menus, progress bars and spinners.
- **Version selection:** automatically retrieves available Minecraft versions and compatible builds.
- **Build selection:** latest, stable (where supported) or manual.
- **Resource configuration:** configurable RAM allocation and server directory.
- **Server configuration:** interactive configuration or sensible defaults.
- **Automatic backups:** backs up existing server files and worlds before overwriting.
- **Server updates:** updates existing installations with rollback on failure.
- **Systemd integration:** optionally generates a systemd service unit.
- **Non-interactive mode:** suitable for automated deployments and scripts.
- **Logging:** optional output logging with ANSI escape sequences removed.
- **Dry-run mode:** preview operations before installation.

## Supported server software

| Software | Type | Build selection |
|---|---|---|
| Paper | Plugin server | Latest / Stable / Manual |
| Purpur | Plugin server | Latest / Manual |
| Folia | Multithreaded plugin server | Latest / Stable / Manual |
| Vanilla | Official server | Latest |
| Fabric | Mod loader | Latest / Manual |
| Quilt | Mod loader | Latest / Manual |

## Requirements

- Bash 4.1 or newer
- curl
- jq 1.6 or newer
- Java Runtime Environment (version depends on the selected Minecraft version)
- tar (for backups)

Linux is the primary target environment. Other Unix-like environments have not necessarily been tested.

## Installation

Clone the repository:

```bash
git clone https://github.com/vassi5552/minecraft-server-auto-installer
cd minecraft-server-auto-installer
```

Make the script executable:

```bash
chmod +x install.sh
```

Run the installer:

```bash
./install.sh
```

Follow the interactive prompts to select your server software, Minecraft version, memory allocation and configuration.

## Usage

### Interactive installation

```bash
./install.sh
```

### Non-interactive installation

Install the latest Paper build for Minecraft 1.21.4 with 8 GB of RAM:

```bash
./install.sh \
  --core paper \
  --mc 1.21.4 \
  --ram 8G \
  --dir minecraft \
  --yes
```

For automated installations, use `--non-interactive` and provide all required selections.

### Dry run

Preview an installation without downloading or writing server files:

```bash
./install.sh --core paper --mc 1.21.4 --dry-run
```

### Update an existing server

```bash
./install.sh --update --dir minecraft
```

World backups are enabled by default.

### Create a backup

```bash
./install.sh --backup --dir minecraft
```

### List available Minecraft versions

```bash
./install.sh --list-versions
```

### List available builds

```bash
./install.sh --list-builds --core paper --mc 1.21.4
```

### Generate a systemd service

Add `--systemd` to an installation command:

```bash
./install.sh --core paper --mc 1.21.4 --systemd
```

The installer generates a service unit inside the server directory. Installing and enabling the unit requires additional manual steps.

### Uninstall

```bash
./install.sh --uninstall --dir minecraft
```

**Warning:** This permanently deletes the specified installation directory and its contents after confirmation.

## Command-line options

| Option | Description |
|---|---|
| `--core CORE` | Select server software |
| `--mc VERSION` | Select Minecraft version |
| `--mode MODE` | Select latest, stable or manual build |
| `--ram SIZE` | Set memory allocation |
| `--dir PATH` | Set installation directory |
| `--yes`, `-y` | Automatically confirm applicable prompts |
| `--allow-root` | Explicitly allow running as root |
| `--non-interactive` | Disable interactive prompts |
| `--systemd` | Generate a systemd service |
| `--dry-run` | Preview operations without downloading or writing |
| `--force` | Allow installation into an existing directory |
| `--no-backup` | Disable automatic world backups |
| `--config FILE` | Load a configuration file |
| `--log FILE` | Write output to a log file |
| `--update` | Update an existing installation |
| `--backup` | Create a world backup |
| `--uninstall` | Remove an installation |
| `--list-versions` | List available Minecraft releases |
| `--list-builds` | List available builds |
| `--help` | Display help |
| `--version` | Display installer version |

Run `./install.sh --help` for the complete usage information.

## Configuration

The installer supports configuration through environment variables and trusted Bash configuration files.

Example `server.conf`:

```bash
CORE="paper"
MC_VERSION="1.21.4"
MODE="latest"
RAM="8G"
SERVER_DIR="minecraft"
```

Load it with:

```bash
./install.sh --config server.conf --non-interactive --yes
```

**Important:** Configuration files are executed as Bash scripts. Only load files you trust.

For automated installations, Minecraft EULA acceptance must be explicitly specified:

```bash
MC_EULA_ACCEPT=true ./install.sh \
  --core paper \
  --mc 1.21.4 \
  --non-interactive \
  --yes
```

This variable represents an explicit acceptance by the operator, not automatic acceptance by the installer.

## Сreators
- Ivan Trojan (vassi5552).
- This is Fedos (SolevayaLomkaKazhiyDen).

## Safety notes

- Review installation options before using `--yes`.
- Avoid running the installer as root unless necessary.
- Stop the Minecraft server before creating world backups.
- Keep independent backups of important worlds.
- `--force` can overwrite existing server files.
- `--uninstall` permanently removes the selected directory.
- Automatic backups do not replace a proper backup strategy.

## Minecraft EULA

By using this installer to deploy Minecraft servers, you remain responsible for complying with the Minecraft End User License Agreement.

Read it before accepting:

https://aka.ms/MinecraftEULA

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.

---

**Contributions, bug reports and suggestions are welcome.**
