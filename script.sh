#!/usr/bin/env bash
set -euo pipefail

APP_DIR="/var/www/4get"
REPO_URL="https://git.lolcat.ca/lolcat/4get"
BIND_IP="127.0.0.1"
PORT="${FOURGET_PORT:-8080}"

PKG_MGR=""
INIT_SYS=""
WEB_USER="www-data"
NGINX_CONF_PATH=""
NGINX_LINK_PATH=""
PHP_SVC=""
PHP_SOCK=""

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Run this script with sudo or as root: sudo $0"
    exit 1
  fi
}

detect_distro() {
  if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
    WEB_USER="www-data"
    NGINX_CONF_PATH="/etc/nginx/sites-available/4get"
    NGINX_LINK_PATH="/etc/nginx/sites-enabled/4get"
  elif command -v pacman >/dev/null 2>&1; then
    PKG_MGR="pacman"
    WEB_USER="http"
    NGINX_CONF_PATH="/etc/nginx/conf.d/4get.conf"
    NGINX_LINK_PATH=""
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
    WEB_USER="nginx"
    NGINX_CONF_PATH="/etc/nginx/conf.d/4get.conf"
    NGINX_LINK_PATH=""
  elif command -v zypper >/dev/null 2>&1; then
    PKG_MGR="zypper"
    WEB_USER="nginx"
    NGINX_CONF_PATH="/etc/nginx/conf.d/4get.conf"
    NGINX_LINK_PATH=""
  elif command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
    WEB_USER="nginx"
    NGINX_CONF_PATH="/etc/nginx/http.d/4get.conf"
    NGINX_LINK_PATH=""
  else
    echo "Unsupported package manager."
    exit 1
  fi

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    INIT_SYS="systemd"
  elif command -v rc-service >/dev/null 2>&1; then
    INIT_SYS="openrc"
  else
    INIT_SYS="none"
  fi
}

install_packages() {
  case "$PKG_MGR" in
    apt)
      apt-get update
      apt-get install -y git nginx php-fpm php-curl php-mbstring php-apcu
      ;;
    pacman)
      pacman -Sy --needed --noconfirm git nginx php php-fpm php-sodium php-apcu
      ;;
    dnf)
      dnf install -y git nginx php-fpm php-curl php-mbstring php-sodium php-pecl-apcu || \
        dnf install -y git nginx php-fpm php-curl php-mbstring php-pecl-apcu || \
        dnf install -y git nginx php-fpm php-curl php-mbstring
      ;;
    zypper)
      zypper --non-interactive refresh
      zypper --non-interactive install git nginx php-fpm php-curl php-mbstring php-sodium php-apcu || \
        zypper --non-interactive install git nginx php-fpm php-curl php-mbstring || true
      ;;
    apk)
      apk update
      apk add --no-cache git nginx php83-fpm php83-curl php83-mbstring php83-sodium php83-pecl-apcu || \
        apk add --no-cache git nginx php-fpm php-curl php-mbstring php-sodium php-pecl-apcu || \
        apk add --no-cache git nginx php-fpm php-curl php-mbstring
      ;;
  esac
}

upgrade_packages() {
  case "$PKG_MGR" in
    apt)
      apt-get update
      apt-get install -y --only-upgrade git nginx php-fpm php-curl php-mbstring php-apcu || true
      ;;
    pacman)
      pacman -Syu --noconfirm git nginx php php-fpm php-sodium php-apcu || true
      ;;
    dnf)
      dnf upgrade -y git nginx php-fpm php-curl php-mbstring php-sodium php-pecl-apcu || true
      ;;
    zypper)
      zypper --non-interactive update git nginx php-fpm php-sodium php-apcu || true
      ;;
    apk)
      apk update
      apk upgrade nginx php*-fpm php*-sodium php*-pecl-apcu || true
      ;;
  esac
}

purge_packages() {
  case "$PKG_MGR" in
    apt)
      apt-get purge -y nginx nginx-common 'php*-fpm' php-curl php-mbstring php-apcu || true
      apt-get autoremove -y || true
      ;;
    pacman)
      pacman -Rns --noconfirm nginx php-fpm || true
      ;;
    dnf)
      dnf remove -y nginx php-fpm php-curl php-mbstring || true
      ;;
    zypper)
      zypper --non-interactive remove nginx php-fpm || true
      ;;
    apk)
      apk del nginx php*-fpm || true
      ;;
  esac
}

enable_php_extensions() {
  local ini_files=()
  local ini ext

  if [[ "$PKG_MGR" == "pacman" ]]; then
    [[ -f /etc/php/php.ini ]] && ini_files+=("/etc/php/php.ini")
    while IFS= read -r -d '' ini; do
      ini_files+=("$ini")
    done < <(find /etc/php/conf.d -maxdepth 1 -name '*.ini' -print0 2>/dev/null || true)

    for ini in "${ini_files[@]}"; do
      for ext in curl mbstring iconv sodium apcu; do
        sed -i -E "s/^;[[:space:]]*extension=${ext}([[:space:]]|$)/extension=${ext}\1/" "$ini"
      done
    done

    if [[ -f /etc/php/php.ini ]]; then
      for ext in sodium apcu; do
        if ! grep -qE "^[[:space:]]*extension=${ext}([[:space:]]|$)" /etc/php/php.ini "${ini_files[@]}" 2>/dev/null; then
          echo "extension=${ext}" >> /etc/php/php.ini
        fi
      done
    fi
  fi
}

verify_php_extensions() {
  local missing=0
  local loaded_cli
  loaded_cli="$(php -m 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"

  for ext in curl mbstring sodium apcu; do
    if ! grep -qx "$ext" <<< "$loaded_cli"; then
      echo "Warning: PHP CLI missing extension '${ext}'." >&2
      missing=1
    fi
  done

  if command -v php-fpm >/dev/null 2>&1; then
    local loaded_fpm
    loaded_fpm="$(php-fpm -m 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
    for ext in sodium apcu; do
      if ! grep -qx "$ext" <<< "$loaded_fpm"; then
        echo "Warning: PHP-FPM missing extension '${ext}'." >&2
        missing=1
      fi
    done
  fi

  return "$missing"
}

detect_php_fpm() {
  local sock svc

  if [[ "$INIT_SYS" == "systemd" ]]; then
    svc="$(systemctl list-unit-files '*fpm*.service' --no-legend 2>/dev/null \
      | awk '$2 != "masked" {print $1}' \
      | sed 's/\.service$//' \
      | sort -V | tail -n 1 || true)"

    if [[ -z "$svc" ]]; then
      svc="$(find /usr/lib/systemd/system /lib/systemd/system /etc/systemd/system \
        -maxdepth 1 -name '*fpm*.service' -type f 2>/dev/null \
        | xargs -r -n1 basename \
        | sed 's/\.service$//' \
        | sort -V | tail -n 1 || true)"
    fi
  elif [[ "$INIT_SYS" == "openrc" ]]; then
    svc="$(find /etc/init.d -name '*php-fpm*' 2>/dev/null | xargs -r -n1 basename | sort -V | tail -n 1 || true)"
  fi

  if [[ -z "${svc:-}" ]]; then
    echo "Error: No PHP-FPM service unit found. Verify your PHP-FPM package installed a service." >&2
    return 1
  fi

  PHP_SVC="$svc"
  sock="$(find /run /run/php /run/php-fpm -maxdepth 2 -name '*fpm*.sock' 2>/dev/null | sort -V | tail -n 1 || true)"
  if [[ -n "$sock" ]]; then
    PHP_SOCK="$sock"
  elif [[ -S "/run/php-fpm/php-fpm.sock" ]]; then
    PHP_SOCK="/run/php-fpm/php-fpm.sock"
  elif [[ -S "/run/php/${PHP_SVC}.sock" ]]; then
    PHP_SOCK="/run/php/${PHP_SVC}.sock"
  elif [[ -S "/run/php/php-fpm.sock" ]]; then
    PHP_SOCK="/run/php/php-fpm.sock"
  else
    PHP_SOCK="/run/php-fpm/php-fpm.sock"
  fi
}

tune_php_fpm() {
  local conf
  while IFS= read -r -d '' conf; do
    if grep -qE '^;?pm\s*=' "$conf"; then
      sed -i -E 's/^;?pm\s*=.*/pm = ondemand/' "$conf"
    else
      echo "pm = ondemand" >> "$conf"
    fi
    if grep -qE '^;?pm\.max_children\s*=' "$conf"; then
      sed -i -E 's/^;?pm\.max_children\s*=.*/pm.max_children = 8/' "$conf"
    else
      echo "pm.max_children = 8" >> "$conf"
    fi
  done < <(find /etc/php /etc/php* -name 'www.conf' -print0 2>/dev/null || true)
}

ensure_nginx_includes() {
  local main_conf="/etc/nginx/nginx.conf"
  [[ -f "$main_conf" ]] || return 0
  if [[ "$PKG_MGR" == "pacman" || "$PKG_MGR" == "dnf" || "$PKG_MGR" == "zypper" ]]; then
    if ! grep -qE 'include\s+/etc/nginx/conf\.d/\*\.conf;' "$main_conf"; then
      sed -i '/http\s*{/a \    include /etc/nginx/conf.d/*.conf;' "$main_conf"
    fi
  fi
}

disable_default_nginx_site() {
  if [[ "$PKG_MGR" == "apt" && -L /etc/nginx/sites-enabled/default ]]; then
    local ans
    read -r -p "Disable default Nginx site on port 80 so only 127.0.0.1:${PORT} is exposed? [Y/n]: " ans
    if [[ -z "$ans" || "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
      rm -f /etc/nginx/sites-enabled/default
    fi
  fi
}

write_nginx_config() {
  mkdir -p "$(dirname "$NGINX_CONF_PATH")"
  cat > "$NGINX_CONF_PATH" <<EOF
server {
    listen ${BIND_IP}:${PORT};
    server_name localhost 127.0.0.1;
    root ${APP_DIR};

    access_log /dev/null;
    error_log /dev/null;

    location / {
        try_files \$uri @php;
    }

    location @php {
        try_files \$uri.php \$uri/index.php =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:${PHP_SOCK};
    }

    location ~* ^(.*)\.php\$ {
        return 301 \$1;
    }
}
EOF
  if [[ -n "$NGINX_LINK_PATH" ]]; then
    mkdir -p "$(dirname "$NGINX_LINK_PATH")"
    ln -sf "$NGINX_CONF_PATH" "$NGINX_LINK_PATH"
  fi
  ensure_nginx_includes
  nginx -t
}

svc_cmd() {
  local action="$1" svc="$2"
  case "$INIT_SYS" in
    systemd)
      case "$action" in
        enable) systemctl enable "$svc" ;;
        start) systemctl start "$svc" ;;
        stop) systemctl stop "$svc" || true ;;
        restart) systemctl restart "$svc" ;;
        reload) systemctl reload "$svc" || true ;;
        status) systemctl is-active "$svc" 2>/dev/null || echo "inactive" ;;
      esac
      ;;
    openrc)
      case "$action" in
        enable) rc-update add "$svc" default >/dev/null 2>&1 || true ;;
        start) rc-service "$svc" start ;;
        stop) rc-service "$svc" stop || true ;;
        restart) rc-service "$svc" restart ;;
        reload) rc-service "$svc" reload || rc-service "$svc" restart || true ;;
        status) rc-service "$svc" status >/dev/null 2>&1 && echo "active" || echo "inactive" ;;
      esac
      ;;
    *)
      echo "Init system not auto-managed; start/stop ${svc} manually."
      ;;
  esac
}

sync_repo() {
  if [[ -d "${APP_DIR}/.git" ]]; then
    git -c safe.directory="$APP_DIR" -C "$APP_DIR" fetch --all --prune
    git -c safe.directory="$APP_DIR" -C "$APP_DIR" pull --ff-only
  else
    rm -rf "$APP_DIR"
    mkdir -p "$APP_DIR"
    git clone "$REPO_URL" "$APP_DIR"
  fi
}

install_4get() {
  local port_input
  read -r -p "Local loopback port [${PORT}]: " port_input
  PORT="${port_input:-$PORT}"
  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
    echo "Invalid port."
    return 1
  fi

  install_packages
  enable_php_extensions
  sync_repo

  tune_php_fpm
  detect_php_fpm
  svc_cmd enable "$PHP_SVC"
  svc_cmd enable nginx
  svc_cmd restart "$PHP_SVC"
  verify_php_extensions || true

  detect_php_fpm
  disable_default_nginx_site
  write_nginx_config
  svc_cmd restart nginx

  chown -R "${WEB_USER}:${WEB_USER}" "$APP_DIR" 2>/dev/null || true

  echo "Installed 4get at http://${BIND_IP}:${PORT} (${PKG_MGR}, ${PHP_SVC}, ${PHP_SOCK})"
}

upgrade_4get() {
  if [[ ! -d "${APP_DIR}/.git" ]]; then
    echo "4get is not installed at ${APP_DIR}."
    return 1
  fi

  upgrade_packages
  enable_php_extensions
  sync_repo

  tune_php_fpm
  detect_php_fpm
  svc_cmd restart "$PHP_SVC"
  verify_php_extensions || true

  detect_php_fpm
  if [[ -f "$NGINX_CONF_PATH" ]]; then
    write_nginx_config
  fi
  svc_cmd restart nginx

  chown -R "${WEB_USER}:${WEB_USER}" "$APP_DIR" 2>/dev/null || true

  echo "Upgraded 4get and restarted services."
}

status_4get() {
  echo "Package mgr:   ${PKG_MGR}"
  echo "Init system:   ${INIT_SYS}"
  echo "App directory: $( [[ -d "$APP_DIR" ]] && echo "present" || echo "missing" )"
  echo "Nginx config:  $( [[ -f "$NGINX_CONF_PATH" ]] && echo "present" || echo "missing" )"
  echo "Nginx status:  $(svc_cmd status nginx)"
  if detect_php_fpm; then
    echo "PHP status:    $(svc_cmd status "$PHP_SVC") (${PHP_SVC}, ${PHP_SOCK})"
  else
    echo "PHP status:    not found"
  fi
  echo "PHP exts:      $(php -m 2>/dev/null | tr '\n' ' ' | grep -oE '(curl|mbstring|sodium|apcu)' | paste -sd ',' - || echo "none")"
  echo "Listeners:"
  ss -tlnp 2>/dev/null | grep -E "127\.0\.0\.1:${PORT}\b|\[::1\]:${PORT}\b" || echo "  none on ${BIND_IP}:${PORT}"
}

start_4get() {
  detect_php_fpm
  svc_cmd start "$PHP_SVC"
  detect_php_fpm
  if [[ -f "$NGINX_CONF_PATH" ]]; then
    write_nginx_config
  fi
  svc_cmd start nginx
  echo "Started services."
}

stop_4get() {
  if detect_php_fpm; then
    svc_cmd stop "$PHP_SVC"
  else
    echo "Warning: No PHP-FPM service unit found to stop." >&2
  fi
  svc_cmd stop nginx
  echo "Stopped services."
}

uninstall_4get() {
  local ans purge_ans
  read -r -p "Remove 4get files and Nginx config? [y/N]: " ans
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]] || return 0

  stop_4get
  [[ -n "$NGINX_LINK_PATH" ]] && rm -f "$NGINX_LINK_PATH"
  rm -rf "$NGINX_CONF_PATH" "$APP_DIR"
  if [[ -f /etc/nginx/nginx.conf ]] && nginx -t >/dev/null 2>&1; then
    svc_cmd reload nginx
  fi

  read -r -p "Also remove nginx and php-fpm packages? [y/N]: " purge_ans
  if [[ "${purge_ans,,}" == "y" || "${purge_ans,,}" == "yes" ]]; then
    purge_packages
  fi

  echo "Uninstalled 4get."
}

menu() {
  while true; do
    echo ""
    echo "4get Native Manager (${PKG_MGR}, 127.0.0.1)"
    echo "1. Install"
    echo "2. Upgrade / Update"
    echo "3. Status"
    echo "4. Start"
    echo "5. Stop"
    echo "6. Uninstall"
    echo "7. Exit"
    read -r -p "Choice [1-7]: " choice

    case "$choice" in
      1) install_4get ;;
      2) upgrade_4get ;;
      3) status_4get ;;
      4) start_4get ;;
      5) stop_4get ;;
      6) uninstall_4get ;;
      7) exit 0 ;;
      *) echo "Invalid option." ;;
    esac
  done
}

require_root
detect_distro
menu
