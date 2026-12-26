A lightweight bash script to install, upgrade, manage, and uninstall a local-only (`127.0.0.1`) **4get** meta-search engine using native **Nginx** and **PHP-FPM** instead of Docker.

## Supported Distributions

The script automatically detects your package manager and init system (`systemd` or `OpenRC`):

- **Debian / Ubuntu** and derivatives (`apt`)
- **Arch Linux** and derivatives (`pacman`)
- **Fedora / RHEL** and derivatives (`dnf`)
- **openSUSE** (`zypper`)
- **Alpine Linux** (`apk`)

*Note: Immutable/atomic distributions (e.g., Fedora Silverblue, NixOS, SteamOS) are not supported.*

## How to Run

1. Download or save the script as `script.sh`.
2. Make it executable:
   ```bash
   chmod +x script.sh
   ```
3. Run:
  ```bash
  sudo ./script.sh
  ```
