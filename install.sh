#!/usr/bin/env bash
# =============================================================================
#  Ubuntu Server Manager
#  Handles: first-time setup, user provisioning, domain/vhost management,
#           database management, and SSL certificate management.
#
#  Usage: sudo /usr/local/sbin/server-manager.sh
#  Requirements: Ubuntu 20.04+ | Run as root or with sudo
# =============================================================================

set -euo pipefail

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header()  { echo -e "\n${BOLD}${BLUE}══════════════════════════════════════════${RESET}"; \
            echo -e "${BOLD}${BLUE}  $*${RESET}"; \
            echo -e "${BOLD}${BLUE}══════════════════════════════════════════${RESET}\n"; }
divider() { echo -e "${BLUE}──────────────────────────────────────────${RESET}"; }

# ── Guard: must be root ───────────────────────────────────────────────────────
if [[ "$EUID" -ne 0 ]]; then
  error "This script must be run as root. Try: sudo $0"
  exit 1
fi

# ── State file — tracks whether first-time setup has been done ────────────────
STATE_FILE="/etc/server-manager.state"

# ── Detect installed web server ───────────────────────────────────────────────
detect_webserver() {
  if systemctl is-active --quiet apache2 2>/dev/null; then
    echo "apache2"
  elif systemctl is-active --quiet nginx 2>/dev/null; then
    echo "nginx"
  elif command -v apache2 &>/dev/null; then
    echo "apache2"
  elif command -v nginx &>/dev/null; then
    echo "nginx"
  else
    echo "none"
  fi
}

# =============================================================================
#  PHASE 0 — FIRST-TIME SETUP
# =============================================================================

run_first_time_setup() {
  header "First-Time Server Setup"

  # ── Choose web server ──────────────────────────────────────────────────────
  echo "Which web server would you like to install?"
  echo "  1) Apache2"
  echo "  2) Nginx"
  read -rp "Choice [1/2]: " WEB_CHOICE
  case "$WEB_CHOICE" in
    1) WEBSERVER="apache2" ;;
    2) WEBSERVER="nginx"   ;;
    *) error "Invalid choice."; exit 1 ;;
  esac

  # ── Update system ──────────────────────────────────────────────────────────
  info "Updating package lists..."
  apt-get update -qq

  # ── Install packages ───────────────────────────────────────────────────────
  info "Installing packages: $WEBSERVER, mysql-server, certbot, acl..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    "$WEBSERVER" \
    mysql-server \
    certbot \
    "python3-certbot-${WEBSERVER}" \
    acl \
    ufw \
    pwgen

  # ── Harden adduser.conf ────────────────────────────────────────────────────
  info "Setting default home directory mode to 700..."
  if grep -q '^DIR_MODE' /etc/adduser.conf; then
    sed -i 's/^DIR_MODE=.*/DIR_MODE=0700/' /etc/adduser.conf
  else
    echo 'DIR_MODE=0700' >> /etc/adduser.conf
  fi

  # ── Create webusers group ──────────────────────────────────────────────────
  if ! getent group webusers &>/dev/null; then
    groupadd webusers
    success "Created group: webusers"
  else
    info "Group webusers already exists — skipping."
  fi

  # ── Lock down /home ────────────────────────────────────────────────────────
  chmod 711 /home
  success "Set /home to mode 711 (no cross-user listing)"

  # ── Lock down /etc/letsencrypt ─────────────────────────────────────────────
  if [[ -d /etc/letsencrypt ]]; then
    chmod 700 /etc/letsencrypt
    [[ -d /etc/letsencrypt/live    ]] && chmod 700 /etc/letsencrypt/live
    [[ -d /etc/letsencrypt/archive ]] && chmod 700 /etc/letsencrypt/archive
    success "Locked down /etc/letsencrypt"
  fi

  # ── Secure MySQL ───────────────────────────────────────────────────────────
  info "Running MySQL secure installation..."
  echo "Please follow the prompts to secure your MySQL installation:"
  mysql_secure_installation || warn "mysql_secure_installation exited non-zero — check manually."

  # ── Enable UFW firewall ────────────────────────────────────────────────────
  info "Configuring UFW firewall..."
  ufw --force reset
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow OpenSSH
  ufw allow 80/tcp
  ufw allow 443/tcp
  ufw --force enable
  success "Firewall configured (SSH, HTTP, HTTPS allowed)"

  # ── Apache-specific hardening ──────────────────────────────────────────────
  if [[ "$WEBSERVER" == "apache2" ]]; then
    a2enmod rewrite ssl headers 2>/dev/null || true
    mkdir -p /etc/apache2/users
    systemctl enable apache2
    systemctl start apache2
    success "Apache2 modules enabled: rewrite, ssl, headers"
  fi

  # ── Nginx-specific setup ───────────────────────────────────────────────────
  if [[ "$WEBSERVER" == "nginx" ]]; then
    mkdir -p /etc/nginx/users
    # Remove the default site to avoid conflicts
    [[ -f /etc/nginx/sites-enabled/default ]] && rm /etc/nginx/sites-enabled/default
    systemctl enable nginx
    systemctl start nginx
    success "Nginx default site removed"
  fi

  # ── Write state file ───────────────────────────────────────────────────────
  echo "WEBSERVER=${WEBSERVER}" > "$STATE_FILE"
  echo "SETUP_DATE=$(date -Iseconds)" >> "$STATE_FILE"
  chmod 600 "$STATE_FILE"

  success "First-time setup complete!"
  divider
  echo -e "  Web server : ${BOLD}${WEBSERVER}${RESET}"
  echo -e "  State file : ${BOLD}${STATE_FILE}${RESET}"
  divider
}

# =============================================================================
#  HELPERS — read state, load webserver type
# =============================================================================

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
  else
    WEBSERVER="$(detect_webserver)"
    if [[ "$WEBSERVER" == "none" ]]; then
      error "No web server detected and first-time setup has not been run."
      error "Please choose option 1 from the main menu first."
      return 1
    fi
  fi
}

# ── Generate a random strong password ─────────────────────────────────────────
gen_password() {
  pwgen -s 20 1 2>/dev/null || tr -dc 'A-Za-z0-9!#%^&*' </dev/urandom | head -c 20
}

# =============================================================================
#  PHASE 1 — ADD A NEW USER
# =============================================================================

add_user() {
  load_state || return 1
  header "Add New User"

  # ── Get username ───────────────────────────────────────────────────────────
  while true; do
    read -rp "Enter new username: " USERNAME
    USERNAME="${USERNAME,,}"   # lowercase
    if [[ -z "$USERNAME" ]]; then
      error "Username cannot be empty."; continue
    fi
    if ! [[ "$USERNAME" =~ ^[a-z][a-z0-9_-]{1,30}$ ]]; then
      error "Username must be 2-31 characters, start with a letter, and contain only a-z 0-9 _ -"
      continue
    fi
    if id "$USERNAME" &>/dev/null; then
      error "User '$USERNAME' already exists."; continue
    fi
    break
  done

  # ── Create system user ─────────────────────────────────────────────────────
  adduser --disabled-password --gecos '' "$USERNAME"
  usermod -aG webusers "$USERNAME"
  chmod 700 "/home/${USERNAME}"
  success "System user '$USERNAME' created"

  # ── Set a password ─────────────────────────────────────────────────────────
  info "Set a password for $USERNAME (leave blank to auto-generate):"
  read -rsp "Password (hidden): " USER_PASS
  echo
  if [[ -z "$USER_PASS" ]]; then
    USER_PASS="$(gen_password)"
    warn "Auto-generated password: ${BOLD}${USER_PASS}${RESET}"
    warn "Please save this — it will NOT be shown again."
  fi
  echo "${USERNAME}:${USER_PASS}" | chpasswd

  # ── Create web root ────────────────────────────────────────────────────────
  mkdir -p "/var/www/${USERNAME}"
  chown "${USERNAME}:webusers" "/var/www/${USERNAME}"
  chmod 750 "/var/www/${USERNAME}"

  # Apply ACL so the web server can read the directory
  setfacl -R  -m "u:www-data:rx" "/var/www/${USERNAME}"
  setfacl -Rd -m "u:www-data:rx" "/var/www/${USERNAME}"

  # Default placeholder page
  cat > "/var/www/${USERNAME}/index.html" <<HTML
<!DOCTYPE html>
<html><head><title>${USERNAME}</title></head>
<body>
  <h1>Welcome, ${USERNAME}!</h1>
  <p>Your web root is ready. Add a domain to go live.</p>
</body></html>
HTML
  chown "${USERNAME}:webusers" "/var/www/${USERNAME}/index.html"
  success "Web root created: /var/www/${USERNAME}"

  # ── MySQL user + default database ─────────────────────────────────────────
  DB_PASS="$(gen_password)"
  DB_NAME="${USERNAME}_default"

  mysql --batch 2>/dev/null <<SQL
CREATE USER IF NOT EXISTS '${USERNAME}'@'localhost' IDENTIFIED BY '${DB_PASS}';
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
GRANT ALL PRIVILEGES ON \`${USERNAME}\\_%\`.* TO '${USERNAME}'@'localhost';
FLUSH PRIVILEGES;
SQL

  # Store credentials privately
  cat > "/home/${USERNAME}/.my.cnf" <<CNF
[client]
user=${USERNAME}
password=${DB_PASS}
CNF
  chmod 600 "/home/${USERNAME}/.my.cnf"
  chown "${USERNAME}:${USERNAME}" "/home/${USERNAME}/.my.cnf"
  success "MySQL user '${USERNAME}' created (access to ${USERNAME}_* databases)"

  # ── Certbot wrapper ────────────────────────────────────────────────────────
  _write_certbot_wrapper "$USERNAME"

  # ── Sudoers rules ──────────────────────────────────────────────────────────
  _write_sudoers "$USERNAME"

  # ── Summary ───────────────────────────────────────────────────────────────
  divider
  echo -e "  ${BOLD}User:${RESET}        $USERNAME"
  echo -e "  ${BOLD}Home:${RESET}        /home/$USERNAME  (mode 700)"
  echo -e "  ${BOLD}Web root:${RESET}    /var/www/$USERNAME"
  echo -e "  ${BOLD}MySQL user:${RESET}  $USERNAME  (default DB: $DB_NAME)"
  echo -e "  ${BOLD}MySQL pass:${RESET}  $DB_PASS"
  echo -e "  ${BOLD}Credentials:${RESET} /home/$USERNAME/.my.cnf"
  echo -e "  ${BOLD}Domains:${RESET}     None yet — run 'Manage Domains' to add one"
  divider
  warn "Save the MySQL password shown above. It is stored in /home/${USERNAME}/.my.cnf (visible only to ${USERNAME} and root)."
}

# =============================================================================
#  PHASE 2 — DOMAIN / VHOST MANAGEMENT
# =============================================================================

manage_domains() {
  load_state || return 1
  header "Domain & Virtual Host Management"

  # Pick a user
  _pick_user || return 1

  echo
  echo "  1) Add / update a domain for $USERNAME"
  echo "  2) Remove a domain from $USERNAME"
  echo "  3) List domains for $USERNAME"
  echo "  4) Back"
  read -rp "Choice: " DCHOICE

  case "$DCHOICE" in
    1) _add_domain     ;;
    2) _remove_domain  ;;
    3) _list_domains   ;;
    4) return 0        ;;
    *) error "Invalid choice" ;;
  esac
}

_add_domain() {
  read -rp "Enter domain (e.g. example.com or sub.example.com): " DOMAIN
  DOMAIN="${DOMAIN,,}"
  if [[ -z "$DOMAIN" ]]; then error "Domain cannot be empty."; return 1; fi

  # Validate domain format (basic check)
  if ! [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9\-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    error "Invalid domain format: $DOMAIN"
    return 1
  fi

  # Check for duplicate across all users (apache/nginx sites-available)
  if [[ "$WEBSERVER" == "apache2" ]]; then
    if grep -r "ServerName ${DOMAIN}" /etc/apache2/sites-available/ &>/dev/null; then
      error "Domain '${DOMAIN}' is already configured for another site."
      return 1
    fi
    _write_apache_vhost "$USERNAME" "$DOMAIN"
  else
    if grep -r "server_name ${DOMAIN}" /etc/nginx/sites-available/ &>/dev/null; then
      error "Domain '${DOMAIN}' is already configured for another site."
      return 1
    fi
    _write_nginx_vhost "$USERNAME" "$DOMAIN"
  fi

  # Offer SSL
  echo
  read -rp "Request a Let's Encrypt SSL certificate for ${DOMAIN} now? [y/N]: " SSL_NOW
  if [[ "${SSL_NOW,,}" == "y" ]]; then
    _request_ssl "$USERNAME" "$DOMAIN"
  else
    info "SSL skipped. Run 'Manage SSL Certificates' later to add HTTPS."
  fi
}

_write_apache_vhost() {
  local USER="$1" DOMAIN="$2"
  local CONF_SRC="/etc/apache2/users/${USER}/${DOMAIN}.conf"
  local CONF_LINK="/etc/apache2/sites-available/${DOMAIN}.conf"

  mkdir -p "/etc/apache2/users/${USER}"
  chown "${USER}:${USER}" "/etc/apache2/users/${USER}"
  chmod 700 "/etc/apache2/users/${USER}"

  cat > "$CONF_SRC" <<VHOST
<VirtualHost *:80>
    ServerName ${DOMAIN}
    ServerAlias www.${DOMAIN}
    DocumentRoot /var/www/${USER}
    ErrorLog  /var/log/apache2/${USER}_${DOMAIN//./_}_error.log
    CustomLog /var/log/apache2/${USER}_${DOMAIN//./_}_access.log combined

    <Directory /var/www/${USER}>
        AllowOverride All
        Require all granted
    </Directory>
</VirtualHost>
VHOST

  chown "${USER}:${USER}" "$CONF_SRC"
  chmod 640 "$CONF_SRC"

  # Symlink into sites-available (root owns the link)
  [[ -L "$CONF_LINK" ]] && rm "$CONF_LINK"
  ln -s "$CONF_SRC" "$CONF_LINK"

  a2ensite "${DOMAIN}.conf" &>/dev/null
  apache2ctl graceful
  success "Apache vhost enabled: ${DOMAIN} → /var/www/${USER}"

  # Update sudoers so user can manage this specific vhost
  _write_sudoers "$USER"

  # Create log files with correct ownership
  touch "/var/log/apache2/${USER}_${DOMAIN//./_}_error.log" \
        "/var/log/apache2/${USER}_${DOMAIN//./_}_access.log"
  chown "root:${USER}" \
        "/var/log/apache2/${USER}_${DOMAIN//./_}_error.log" \
        "/var/log/apache2/${USER}_${DOMAIN//./_}_access.log"
  chmod 640 \
        "/var/log/apache2/${USER}_${DOMAIN//./_}_error.log" \
        "/var/log/apache2/${USER}_${DOMAIN//./_}_access.log"
}

_write_nginx_vhost() {
  local USER="$1" DOMAIN="$2"
  local CONF_SRC="/etc/nginx/users/${USER}/${DOMAIN}.conf"
  local CONF_AVAIL="/etc/nginx/sites-available/${DOMAIN}.conf"
  local CONF_ENABLED="/etc/nginx/sites-enabled/${DOMAIN}.conf"

  mkdir -p "/etc/nginx/users/${USER}"
  chown "${USER}:${USER}" "/etc/nginx/users/${USER}"
  chmod 700 "/etc/nginx/users/${USER}"

  cat > "$CONF_SRC" <<VHOST
server {
    listen 80;
    server_name ${DOMAIN} www.${DOMAIN};
    root /var/www/${USER};
    index index.html index.php;

    access_log /var/log/nginx/${USER}_${DOMAIN//./_}_access.log;
    error_log  /var/log/nginx/${USER}_${DOMAIN//./_}_error.log;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
VHOST

  chown "${USER}:${USER}" "$CONF_SRC"
  chmod 640 "$CONF_SRC"

  [[ -L "$CONF_AVAIL"   ]] && rm "$CONF_AVAIL"
  [[ -L "$CONF_ENABLED" ]] && rm "$CONF_ENABLED"
  ln -s "$CONF_SRC" "$CONF_AVAIL"
  ln -s "$CONF_AVAIL" "$CONF_ENABLED"

  nginx -t && systemctl reload nginx
  success "Nginx server block enabled: ${DOMAIN} → /var/www/${USER}"
  _write_sudoers "$USER"
}

_remove_domain() {
  read -rp "Enter domain to remove: " DOMAIN
  DOMAIN="${DOMAIN,,}"

  if [[ "$WEBSERVER" == "apache2" ]]; then
    local CONF="/etc/apache2/sites-available/${DOMAIN}.conf"
    if [[ ! -f "$CONF" ]]; then error "Domain not found: $DOMAIN"; return 1; fi
    a2dissite "${DOMAIN}.conf" &>/dev/null || true
    rm -f "$CONF" "/etc/apache2/users/${USERNAME}/${DOMAIN}.conf"
    apache2ctl graceful
  else
    local CONF_E="/etc/nginx/sites-enabled/${DOMAIN}.conf"
    local CONF_A="/etc/nginx/sites-available/${DOMAIN}.conf"
    if [[ ! -L "$CONF_E" && ! -f "$CONF_A" ]]; then
      error "Domain not found: $DOMAIN"; return 1
    fi
    rm -f "$CONF_E" "$CONF_A" "/etc/nginx/users/${USERNAME}/${DOMAIN}.conf"
    nginx -t && systemctl reload nginx
  fi
  success "Domain removed: $DOMAIN"
  _write_sudoers "$USERNAME"
}

_list_domains() {
  info "Domains configured for $USERNAME:"
  if [[ "$WEBSERVER" == "apache2" ]]; then
    local dir="/etc/apache2/users/${USERNAME}"
    if [[ -d "$dir" ]]; then
      find "$dir" -name '*.conf' -exec basename {} .conf \; | sort
    else
      echo "  (none)"
    fi
  else
    local dir="/etc/nginx/users/${USERNAME}"
    if [[ -d "$dir" ]]; then
      find "$dir" -name '*.conf' -exec basename {} .conf \; | sort
    else
      echo "  (none)"
    fi
  fi
}

# =============================================================================
#  PHASE 3 — SSL CERTIFICATE MANAGEMENT
# =============================================================================

manage_ssl() {
  load_state || return 1
  header "SSL Certificate Management"

  _pick_user || return 1

  echo
  echo "  1) Request certificate for a domain"
  echo "  2) Renew all certificates (dry run)"
  echo "  3) Renew all certificates (live)"
  echo "  4) List certificates for $USERNAME"
  echo "  5) Back"
  read -rp "Choice: " SCHOICE

  case "$SCHOICE" in
    1)
      _list_domains
      read -rp "Enter domain to issue certificate for: " DOMAIN
      DOMAIN="${DOMAIN,,}"
      _request_ssl "$USERNAME" "$DOMAIN"
      ;;
    2) certbot renew --dry-run ;;
    3) certbot renew ;;
    4) _list_ssl_certs "$USERNAME" ;;
    5) return 0 ;;
    *) error "Invalid choice" ;;
  esac
}

_request_ssl() {
  local USER="$1" DOMAIN="$2"

  info "Requesting Let's Encrypt certificate for ${DOMAIN}..."

  local WRAPPER="/usr/local/bin/certbot-${USER}"
  if [[ ! -f "$WRAPPER" ]]; then
    error "Certbot wrapper not found for $USER. Re-run user setup."
    return 1
  fi

  if [[ "$WEBSERVER" == "apache2" ]]; then
    "$WRAPPER" --apache -d "$DOMAIN" -d "www.${DOMAIN}" --non-interactive --agree-tos \
      --email "webmaster@${DOMAIN}" --redirect || {
      error "Certbot failed. Make sure DNS for $DOMAIN points to this server."
      return 1
    }
  else
    "$WRAPPER" --nginx -d "$DOMAIN" -d "www.${DOMAIN}" --non-interactive --agree-tos \
      --email "webmaster@${DOMAIN}" --redirect || {
      error "Certbot failed. Make sure DNS for $DOMAIN points to this server."
      return 1
    }
  fi
  success "SSL certificate issued for ${DOMAIN}"
}

_list_ssl_certs() {
  local USER="$1"
  info "Certificates where a vhost exists for $USER:"
  if [[ "$WEBSERVER" == "apache2" ]]; then
    local dir="/etc/apache2/users/${USER}"
  else
    local dir="/etc/nginx/users/${USER}"
  fi
  if [[ -d "$dir" ]]; then
    for conf in "$dir"/*.conf 2>/dev/null; do
      [[ -f "$conf" ]] || continue
      domain="$(basename "$conf" .conf)"
      if [[ -d "/etc/letsencrypt/live/${domain}" ]]; then
        echo "  ✔ ${domain} — certificate exists"
        expiry="$(openssl x509 -enddate -noout \
          -in "/etc/letsencrypt/live/${domain}/cert.pem" 2>/dev/null | cut -d= -f2)"
        echo "    Expires: ${expiry}"
      else
        echo "  ✘ ${domain} — no certificate"
      fi
    done
  else
    echo "  (no vhosts configured for $USER)"
  fi
}

# =============================================================================
#  PHASE 4 — DATABASE MANAGEMENT
# =============================================================================

manage_databases() {
  load_state || return 1
  header "Database Management"

  _pick_user || return 1

  echo
  echo "  1) Create a new database for $USERNAME"
  echo "  2) List databases for $USERNAME"
  echo "  3) Reset MySQL password for $USERNAME"
  echo "  4) Back"
  read -rp "Choice: " DBCHOICE

  case "$DBCHOICE" in
    1) _create_database "$USERNAME" ;;
    2) _list_databases  "$USERNAME" ;;
    3) _reset_db_pass   "$USERNAME" ;;
    4) return 0 ;;
    *) error "Invalid choice" ;;
  esac
}

_create_database() {
  local USER="$1"
  read -rp "New database name (will be prefixed with ${USER}_): " DBNAME
  DBNAME="${DBNAME,,}"
  if [[ -z "$DBNAME" ]]; then error "Database name cannot be empty."; return 1; fi
  FULL_DB="${USER}_${DBNAME}"

  mysql --batch 2>/dev/null <<SQL
CREATE DATABASE IF NOT EXISTS \`${FULL_DB}\`;
GRANT ALL PRIVILEGES ON \`${FULL_DB}\`.* TO '${USER}'@'localhost';
FLUSH PRIVILEGES;
SQL
  success "Database created: ${FULL_DB}"
}

_list_databases() {
  local USER="$1"
  info "Databases for $USER:"
  mysql --batch -e "SHOW DATABASES LIKE '${USER}\\_%';" 2>/dev/null | tail -n +2 | \
    while IFS= read -r db; do echo "  - ${db}"; done
}

_reset_db_pass() {
  local USER="$1"
  local NEW_PASS
  read -rsp "New MySQL password for ${USER} (leave blank to auto-generate): " NEW_PASS
  echo
  if [[ -z "$NEW_PASS" ]]; then
    NEW_PASS="$(gen_password)"
    warn "Auto-generated: ${BOLD}${NEW_PASS}${RESET}"
  fi

  mysql --batch 2>/dev/null <<SQL
ALTER USER '${USER}'@'localhost' IDENTIFIED BY '${NEW_PASS}';
FLUSH PRIVILEGES;
SQL

  # Update .my.cnf
  cat > "/home/${USER}/.my.cnf" <<CNF
[client]
user=${USER}
password=${NEW_PASS}
CNF
  chmod 600 "/home/${USER}/.my.cnf"
  chown "${USER}:${USER}" "/home/${USER}/.my.cnf"

  success "MySQL password updated for $USER and saved to /home/${USER}/.my.cnf"
}

# =============================================================================
#  PHASE 5 — REMOVE A USER
# =============================================================================

remove_user() {
  load_state || return 1
  header "Remove User"

  _pick_user || return 1

  warn "This will PERMANENTLY delete user ${USERNAME}, their web root, all their"
  warn "databases, vhosts, SSL wrappers, and sudoers rules."
  warn "MySQL databases must be dropped manually to prevent accidental data loss."
  echo
  read -rp "Type the username again to confirm deletion: " CONFIRM
  if [[ "$CONFIRM" != "$USERNAME" ]]; then
    info "Confirmation mismatch — aborting."; return 1
  fi

  # Remove vhosts
  if [[ "$WEBSERVER" == "apache2" ]]; then
    local dir="/etc/apache2/users/${USERNAME}"
    if [[ -d "$dir" ]]; then
      for conf in "$dir"/*.conf; do
        [[ -f "$conf" ]] || continue
        domain="$(basename "$conf" .conf)"
        a2dissite "${domain}.conf" &>/dev/null || true
        rm -f "/etc/apache2/sites-available/${domain}.conf"
      done
      apache2ctl graceful
    fi
    rm -rf "/etc/apache2/users/${USERNAME}"
  else
    local dir="/etc/nginx/users/${USERNAME}"
    if [[ -d "$dir" ]]; then
      for conf in "$dir"/*.conf; do
        [[ -f "$conf" ]] || continue
        domain="$(basename "$conf" .conf)"
        rm -f "/etc/nginx/sites-enabled/${domain}.conf" \
              "/etc/nginx/sites-available/${domain}.conf"
      done
      nginx -t && systemctl reload nginx
    fi
    rm -rf "/etc/nginx/users/${USERNAME}"
  fi

  # Remove sudoers
  rm -f "/etc/sudoers.d/${USERNAME}-web"

  # Remove certbot wrapper
  rm -f "/usr/local/bin/certbot-${USERNAME}"

  # Remove MySQL user (databases left intact by design)
  mysql --batch 2>/dev/null <<SQL || warn "MySQL user removal failed — remove manually."
DROP USER IF EXISTS '${USERNAME}'@'localhost';
FLUSH PRIVILEGES;
SQL

  warn "MySQL DATABASES for ${USERNAME} were NOT deleted. Drop them manually if needed:"
  _list_databases "$USERNAME" 2>/dev/null || true

  # Remove web root
  rm -rf "/var/www/${USERNAME}"

  # Remove system user and home directory
  deluser --remove-home "$USERNAME" 2>/dev/null || userdel -r "$USERNAME" 2>/dev/null || true

  success "User $USERNAME removed successfully."
}

# =============================================================================
#  PHASE 6 — SECURITY AUDIT
# =============================================================================

run_audit() {
  load_state || return 1
  header "Security Audit"

  echo "── Home directory permissions ─────────────────────────────────────────"
  stat -c '  %a  %-20U  %n' /home/* 2>/dev/null || echo "  (no home dirs)"

  echo
  echo "── Web root permissions ───────────────────────────────────────────────"
  stat -c '  %a  %-20U  %n' /var/www/* 2>/dev/null | grep -v '^  .*html$' || echo "  (none)"

  echo
  echo "── /home access mode (should be 711) ──────────────────────────────────"
  stat -c '  %a  %n' /home

  echo
  echo "── /etc/letsencrypt access (should be 700) ────────────────────────────"
  [[ -d /etc/letsencrypt ]] && \
    stat -c '  %a  %n' /etc/letsencrypt \
                        /etc/letsencrypt/live \
                        /etc/letsencrypt/archive 2>/dev/null || echo "  (not installed)"

  echo
  echo "── Sudoers drop-ins ───────────────────────────────────────────────────"
  ls -la /etc/sudoers.d/ 2>/dev/null | grep -v '^total' | grep -v README || echo "  (none)"

  echo
  echo "── World-readable files in /home (should be empty) ────────────────────"
  WORLD_READABLE="$(find /home -maxdepth 4 -perm /o+r -not -type d 2>/dev/null)"
  if [[ -n "$WORLD_READABLE" ]]; then
    warn "Found world-readable files:"
    echo "$WORLD_READABLE" | while IFS= read -r f; do echo "  $f"; done
  else
    success "No world-readable files in /home"
  fi

  echo
  echo "── MySQL users ────────────────────────────────────────────────────────"
  mysql --batch -e "SELECT user, host FROM mysql.user WHERE user NOT IN ('root','mysql.sys','mysql.infoschema','mysql.session','debian-sys-maint') ORDER BY user;" 2>/dev/null || echo "  (cannot query — run as root with mysql configured)"

  echo
  success "Audit complete."
}

# =============================================================================
#  INTERNAL HELPERS
# =============================================================================

# Let operator pick from existing users
_pick_user() {
  local USERS
  USERS="$(getent group webusers 2>/dev/null | cut -d: -f4 | tr ',' '\n' | grep -v '^$' | sort || true)"
  if [[ -z "$USERS" ]]; then
    error "No managed users found (group 'webusers' is empty)."; return 1
  fi

  echo "Managed users:"
  local i=1
  local USER_ARRAY=()
  while IFS= read -r u; do
    echo "  $i) $u"
    USER_ARRAY+=("$u")
    ((i++))
  done <<< "$USERS"

  read -rp "Select user number: " UNUM
  if ! [[ "$UNUM" =~ ^[0-9]+$ ]] || (( UNUM < 1 || UNUM > ${#USER_ARRAY[@]} )); then
    error "Invalid selection."; return 1
  fi
  USERNAME="${USER_ARRAY[$((UNUM-1))]}"
  info "Selected user: $USERNAME"
}

# Write/refresh certbot wrapper for a user
_write_certbot_wrapper() {
  local USER="$1"
  local WRAPPER="/usr/local/bin/certbot-${USER}"
  cat > "$WRAPPER" <<'WRAPPER'
#!/usr/bin/env bash
# Certbot wrapper — runs certbot with full privileges but scoped via sudoers.
exec /usr/bin/certbot "$@"
WRAPPER
  chmod 700 "$WRAPPER"
  chown root:root "$WRAPPER"
  success "Certbot wrapper: $WRAPPER"
}

# Write/refresh the sudoers file for a user based on their current vhosts
_write_sudoers() {
  local USER="$1"
  local SUDOERS_FILE="/etc/sudoers.d/${USER}-web"
  local RULES=""

  if [[ "$WEBSERVER" == "apache2" ]]; then
    local dir="/etc/apache2/users/${USER}"
    local SITE_CMDS=""
    if [[ -d "$dir" ]]; then
      for conf in "$dir"/*.conf; do
        [[ -f "$conf" ]] || continue
        domain="$(basename "$conf" .conf)"
        SITE_CMDS+="/usr/sbin/a2ensite ${domain}.conf, /usr/sbin/a2dissite ${domain}.conf, "
      done
    fi
    RULES="${USER} ALL=(root) NOPASSWD: ${SITE_CMDS}/usr/sbin/apache2ctl graceful, /usr/local/bin/certbot-${USER}"
  else
    RULES="${USER} ALL=(root) NOPASSWD: /usr/sbin/nginx -t, /usr/sbin/nginx -s reload, /usr/local/bin/certbot-${USER}"
  fi

  echo "$RULES" > "$SUDOERS_FILE"
  chmod 440 "$SUDOERS_FILE"
  success "Sudoers rules written: $SUDOERS_FILE"
}

# =============================================================================
#  MAIN MENU
# =============================================================================

main_menu() {
  while true; do
    clear
    echo -e "${BOLD}${BLUE}"
    echo "  ╔══════════════════════════════════════════╗"
    echo "  ║        Ubuntu Server Manager             ║"
    echo "  ╚══════════════════════════════════════════╝"
    echo -e "${RESET}"

    # Show setup status
    if [[ -f "$STATE_FILE" ]]; then
      source "$STATE_FILE"
      echo -e "  Web server : ${GREEN}${WEBSERVER}${RESET}   Setup : ${GREEN}complete${RESET}"
    else
      echo -e "  Setup      : ${YELLOW}NOT done — run option 1 first${RESET}"
    fi
    echo

    echo "  1) First-time server setup"
    echo "  2) Add a new user"
    echo "  3) Manage domains & virtual hosts"
    echo "  4) Manage SSL certificates"
    echo "  5) Manage databases"
    echo "  6) Remove a user"
    echo "  7) Security audit"
    echo "  8) Exit"
    echo
    read -rp "  Choice [1-8]: " CHOICE

    case "$CHOICE" in
      1) run_first_time_setup ;;
      2) add_user             ;;
      3) manage_domains       ;;
      4) manage_ssl           ;;
      5) manage_databases     ;;
      6) remove_user          ;;
      7) run_audit            ;;
      8) echo "Bye!"; exit 0  ;;
      *) error "Invalid choice — please enter 1 to 8." ;;
    esac

    echo
    read -rp "  Press Enter to return to menu..."
  done
}

# ── Entry point ───────────────────────────────────────────────────────────────
main_menu
