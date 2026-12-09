# minecraft-server-auto-installer

A Bash-based installer for Minecraft dedicated servers supporting Paper, Purpur, Folia, Vanilla, Fabric, and Quilt. It offers a clean interactive terminal UI for guided setup and a fully non-interactive CLI/config mode for automation. The installer handles version and build selection, downloads with progress and checksum verification, EULA and server.properties setup, start script and systemd unit generation, world backups, safe in-place updates with rollback, and dry-run/logging support.

Key advantages

    Guided or automated: interactive menus for user, flags/env/config for scripts and CI.

    Safer by design: checksum verification, atomic downloads, update rollback, backups, and root-run guard.

    Practical output: ready-to-use start.sh, optional systemd unit, and sensible server configuration.

    Terminal-friendly: spinner/progress UI on /dev/tty, clean logs and pipes, NO_COLOR and ASCII fallbacks.

    Lightweight: pure Bash 4.1+, with only the expected external tools such as curl, jq, java, and tar.
## Features

- **Multiple server types:** Paper, Purpur, Folia, Vanilla, Fabric and Quilt.
- **Interactive interface:** keyboard navigation, menus, progress bars and spinners.
- **Version selection:** automatically retrieves available Minecraft versions and compatible builds.
- **Build selection:** latest, stable (where supported) or manual.
- **Resource configuration:** configurable RAM allocation and server directory.
- **Server configuration:** interactive configuration or sensible defaults.
- **Automatic backups:** `--force` creates `.bak.<timestamp>` copies of existing files the installer may overwrite; world archives are created unless `--no-backup` is used.
- **Server updates:** updates existing installations with rollback on failure; previous jar files are saved in `backups/update-<timestamp>/`.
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
- Java Runtime Environment (version depends on the selected Minecraft version; Minecraft 26.x+ requires Java 25). The Fabric installer requires Java 8+, and the Quilt installer requires Java 17+.
- tar (for backups)
- Installation folder must not contain spaces or other whitespace.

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

Install the latest Paper build for Minecraft 1.21.4 with 8 GB of RAM. Use `--non-interactive` to disable menus and prompts; `--yes` alone only answers confirmation prompts, so selection menus are still shown:

```bash
./install.sh \
  --core paper \
  --mc 1.21.4 \
  --ram 8G \
  --dir minecraft \
  --non-interactive \
  --yes
```

Provide all required selections through flags, configuration files or environment variables. `--mode manual` requires interactive input and cannot be used in non-interactive mode.

### Dry run

Preview an installation without downloading or writing server files:

```bash
./install.sh --core paper --mc 1.21.4 --dry-run
```

### Update an existing server

`--update` requires `--dir`, `--core` and `--mc`. You can provide `--core` and `--mc` as options or select them through the interactive prompts. For non-interactive updates, provide both options explicitly:

```bash
./install.sh --update --dir minecraft --core paper --mc 1.21.4 --non-interactive --yes
```

World backups are enabled by default. Previous jar files are kept in `minecraft/backups/update-<timestamp>/` for rollback.

When `--force` is used on an existing installation, files the installer may overwrite also receive `.bak.<timestamp>` copies in the server directory. `--no-backup` disables only the world archive (which also includes `server.properties`); it does not disable these `.bak` files or the update rollback copies.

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
| `--mode MODE` | Select latest (default), stable or manual build; manual requires interactive input |
| `--ram SIZE` | Set memory allocation (default: `4G`) |
| `--dir PATH` | Set installation directory (default: `server-<core>-<mc>`; must not contain spaces) |
| `--yes`, `-y` | Automatically answer yes to confirmation prompts; menus are still shown |
| `--allow-root` | Explicitly allow running as root |
| `--non-interactive` | Disable prompts; provide all required selections via flags/config/environment |
| `--systemd` | Generate a systemd service |
| `--dry-run` | Preview operations without downloading or writing |
| `--force` | Allow installation into an existing directory |
| `--no-backup` | Disable world archives only; does not disable `.bak.<timestamp>` files or update rollback copies |
| `--config FILE` | Load a configuration file; may be repeated (loaded in order, with CLI options taking precedence) |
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

The installer supports configuration through environment variables and trusted Bash configuration files. `--config` may be repeated; files are loaded in order, and command-line options override their values.

Key environment variables:

- `NO_COLOR` — disable colored output.
- `MC_INSTALLER_USER_AGENT` — set a custom API User-Agent.
- `CONFIG_FILE` — load a configuration file before any `--config` files.
- `MC_VERSION`, `CORE`, `MODE`, `RAM`, `SERVER_DIR` — set the corresponding server selections.
- `MC_EULA_ACCEPT=true` — explicitly accept the Minecraft EULA in automated runs.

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
- This is Fedos (SolevayaLomkaKazhdiyDen).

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
