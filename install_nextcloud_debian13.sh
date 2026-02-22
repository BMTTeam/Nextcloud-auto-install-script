#!/usr/bin/env bash
#
# Hardened Nextcloud installation script
# Target OS:  Debian 13+
# Web server: Apache (mpm_event + PHP-FPM, HTTP/2)
# Database:   PostgreSQL (default) or MariaDB
# Extras:     Redis, APCu, Let's Encrypt, coturn (TURN/STUN), iptables
#
# ################
# Owner: BMT Team
# https://bmt.bg
# ################
# Run as root.
#

set -euo pipefail

###############################################################################
# GLOBALS
###############################################################################

LOG_FILE="/var/log/nextcloud_install.log"
WEBROOT="/var/www/nextcloud"
NC_BACKUP_DIR="/var/www/nextcloud.bak-$(date +%Y%m%d%H%M%S)"

# Will be populated during user input
domain=""
data_dir=""
db_type=""
db_name=""
db_user=""
db_pass=""
nc_admin_user="nc_admin"
nc_admin_pass=""
ssl_enabled="no"
turn_mode=""        # local | remote | skip
turn_remote_host=""
turn_remote_secret=""
turn_secret=""
php_ver=""          # detected at runtime

###############################################################################
# LOGGING
###############################################################################

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

warn() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] WARNING: $*" | tee -a "$LOG_FILE"
}

error_exit() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*" | tee -a "$LOG_FILE" >&2
    exit 1
}

###############################################################################
# PRE-FLIGHT CHECKS
###############################################################################

check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        error_exit "This script must be run as root."
    fi
}

check_os() {
    if [[ -r /etc/os-release ]]; then
        . /etc/os-release
        if [[ "${ID}" != "debian" ]]; then
            warn "This is not Debian (detected: ${ID}). Continuing anyway."
        else
            log "Detected: ${PRETTY_NAME}"
            if [[ "${VERSION_ID%%.*}" -lt 13 ]]; then
                warn "This script targets Debian 13+. You are on ${VERSION_ID}. Continuing anyway."
            fi
        fi
    else
        warn "/etc/os-release not found. Cannot verify OS version."
    fi
}

check_existing_nextcloud() {
    if [[ -f "${WEBROOT}/config/config.php" ]]; then
        echo
        echo "=========================================================="
        echo " WARNING: Existing Nextcloud installation detected!"
        echo " Path: ${WEBROOT}"
        echo "=========================================================="
        echo "Options:"
        echo "  1) Exit (default, recommended)"
        echo "  2) Backup existing dir and proceed with fresh install"
        read -r -p "Choice [1-2, default 1]: " nc_exist_choice
        case "${nc_exist_choice:-1}" in
            2)
                log "Moving existing Nextcloud to ${NC_BACKUP_DIR}..."
                mv "${WEBROOT}" "${NC_BACKUP_DIR}"
                log "Backup created at ${NC_BACKUP_DIR}."
                ;;
            *)
                error_exit "Aborted by user. Existing installation preserved."
                ;;
        esac
    elif [[ -d "${WEBROOT}" ]]; then
        echo
        warn "Directory ${WEBROOT} exists but no config.php found (incomplete install?)."
        echo "Options:"
        echo "  1) Exit (default)"
        echo "  2) Move it to backup and continue"
        read -r -p "Choice [1-2, default 1]: " nc_dir_choice
        case "${nc_dir_choice:-1}" in
            2)
                log "Moving ${WEBROOT} to ${NC_BACKUP_DIR}..."
                mv "${WEBROOT}" "${NC_BACKUP_DIR}"
                log "Backup created at ${NC_BACKUP_DIR}."
                ;;
            *)
                error_exit "Aborted by user."
                ;;
        esac
    fi
}

check_port_conflicts() {
    log "Checking for port conflicts..."
    local ports=(80 443 5432 3306)
    local conflict=0

    for port in "${ports[@]}"; do
        if ss -tlnp 2>/dev/null | grep -q ":${port} " || \
           ss -ulnp 2>/dev/null | grep -q ":${port} "; then
            warn "Port ${port} is already in use by another process."
            conflict=1
        fi
    done

    if [[ "$conflict" -eq 1 ]]; then
        echo
        warn "One or more ports are already in use. This may cause conflicts."
        read -r -p "Continue anyway? [y/N]: " port_cont
        if [[ ! "$port_cont" =~ ^[Yy]$ ]]; then
            error_exit "Aborted due to port conflicts."
        fi
    else
        log "No port conflicts detected."
    fi
}

###############################################################################
# HELPERS
###############################################################################

generate_password() {
    tr -dc 'A-Za-z0-9!@#%^&*()-_=+,.?' </dev/urandom | head -c 28
}

prompt_nonempty() {
    local prompt="$1"
    local var
    while true; do
        read -r -p "$prompt" var
        if [[ -n "$var" ]]; then
            echo "$var"
            return 0
        fi
        echo "  Value cannot be empty. Please try again."
    done
}

detect_php_version() {
    # Detect the default PHP version available on the system
    php_ver=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)
    if [[ -z "$php_ver" ]]; then
        # PHP not yet installed; will detect after installation
        php_ver=""
    fi
}

###############################################################################
# USER INPUT
###############################################################################

get_user_input() {
    echo
    echo "============================================================"
    echo " Nextcloud Installation - Configuration"
    echo "============================================================"
    echo

    # Domain
    domain="$(prompt_nonempty 'Enter FQDN for Nextcloud (e.g. cloud.example.com): ')"

    # Data directory
    read -r -p "Enter data directory path (default: /srv/nextcloud-data): " data_dir
    data_dir="${data_dir:-/srv/nextcloud-data}"

    # Database type
    echo
    echo "Select database type:"
    echo "  1) PostgreSQL (default)"
    echo "  2) MariaDB"
    read -r -p "Choice [1-2, default 1]: " db_choice
    case "${db_choice:-1}" in
        2) db_type="mariadb" ;;
        *) db_type="postgresql" ;;
    esac

    read -r -p "Database name (default: nextcloud): " db_name
    db_name="${db_name:-nextcloud}"

    read -r -p "Database user (default: nc_user): " db_user
    db_user="${db_user:-nc_user}"

    db_pass="$(generate_password)"
    nc_admin_pass="$(generate_password)"

    # SSL
    echo
    read -r -p "Enable HTTPS with Let's Encrypt? [y/N]: " ssl_input
    if [[ "$ssl_input" =~ ^[Yy]$ ]]; then
        ssl_enabled="yes"
    else
        ssl_enabled="no"
        echo
        echo "  *** WARNING ***"
        echo "  HTTP/2 requires HTTPS to function in all browsers."
        echo "  Apache will be configured with 'Protocols h2 http/1.1',"
        echo "  but HTTP/2 will remain inactive until SSL is enabled."
        echo
    fi

    # TURN / coturn
    echo
    echo "Configure TURN server for Nextcloud Talk:"
    echo "  1) Install local coturn (default)"
    echo "  2) Use remote TURN server"
    echo "  3) Skip (configure later)"
    read -r -p "Choice [1-3, default 1]: " turn_choice
    case "${turn_choice:-1}" in
        2)
            turn_mode="remote"
            turn_remote_host="$(prompt_nonempty '  Remote TURN server address (e.g. turn.example.com:3478): ')"
            read -r -p "  TURN shared secret/password (leave empty if none): " turn_remote_secret
            ;;
        3)
            turn_mode="skip"
            ;;
        *)
            turn_mode="local"
            turn_secret="$(generate_password)"
            ;;
    esac

    # Summary (no passwords)
    echo
    echo "============================================================"
    echo " Configuration summary"
    echo "============================================================"
    echo "  Domain:         ${domain}"
    echo "  Data directory: ${data_dir}"
    echo "  Database type:  ${db_type}"
    echo "  Database name:  ${db_name}"
    echo "  Database user:  ${db_user}"
    echo "  Admin user:     ${nc_admin_user}"
    echo "  HTTPS/SSL:      ${ssl_enabled}"
    echo "  TURN mode:      ${turn_mode}"
    [[ "$turn_mode" == "remote" ]] && echo "  TURN host:      ${turn_remote_host}"
    echo "============================================================"
    echo

    read -r -p "Proceed with installation? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        error_exit "Installation aborted by user."
    fi
}

###############################################################################
# PACKAGES
###############################################################################

install_base_packages() {
    log "Updating system packages..."
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y

    log "Installing base utilities..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        lsb-release ca-certificates curl wget gnupg \
        software-properties-common unzip bzip2 \
        iproute2 net-tools iptables iptables-persistent \
        cron

    log "Installing Apache..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y apache2

    log "Installing PHP and extensions..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        php php-cli php-fpm \
        php-gd php-mbstring php-xml php-curl php-zip \
        php-intl php-bcmath php-gmp php-imagick \
        php-apcu php-redis

    # Detect PHP version now that it is installed
    php_ver=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
    log "Detected PHP version: ${php_ver}"

    log "Installing Redis..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y redis-server
}

###############################################################################
# PHP-FPM
###############################################################################

configure_php_fpm() {
    log "Configuring PHP ${php_ver} for Nextcloud..."

    local php_ini="/etc/php/${php_ver}/fpm/php.ini"
    if [[ -f "$php_ini" ]]; then
        sed -i 's/^memory_limit\s*=.*/memory_limit = 512M/'         "$php_ini"
        sed -i 's/^upload_max_filesize\s*=.*/upload_max_filesize = 512M/' "$php_ini"
        sed -i 's/^post_max_size\s*=.*/post_max_size = 512M/'       "$php_ini"
        sed -i 's/^max_execution_time\s*=.*/max_execution_time = 3600/' "$php_ini"
        sed -i 's/^;date.timezone\s*=.*/date.timezone = Europe\/Sofia/' "$php_ini"
        sed -i 's/^date.timezone\s*=.*/date.timezone = Europe\/Sofia/' "$php_ini"
    else
        warn "PHP FPM php.ini not found at ${php_ini}. Skipping PHP tuning."
    fi

    # Enable APCu for CLI (needed for occ commands)
    local apcu_ini="/etc/php/${php_ver}/mods-available/apcu.ini"
    if [[ -f "$apcu_ini" ]]; then
        if ! grep -q "apc.enable_cli=1" "$apcu_ini"; then
            echo "apc.enable_cli=1" >> "$apcu_ini"
        fi
    fi

    # OPcache tuning
    local opcache_ini="/etc/php/${php_ver}/fpm/conf.d/10-opcache.ini"
    if [[ -f "$opcache_ini" ]]; then
        cat >> "$opcache_ini" <<EOF

; Nextcloud recommended OPcache settings
opcache.enable=1
opcache.interned_strings_buffer=16
opcache.max_accelerated_files=10000
opcache.memory_consumption=128
opcache.save_comments=1
opcache.revalidate_freq=1
EOF
    fi

    log "Creating dedicated PHP-FPM pool for Nextcloud..."
    local pool_conf="/etc/php/${php_ver}/fpm/pool.d/nextcloud.conf"

    # Disable the default www pool to avoid resource waste
    if [[ -f "/etc/php/${php_ver}/fpm/pool.d/www.conf" ]]; then
        mv "/etc/php/${php_ver}/fpm/pool.d/www.conf" \
           "/etc/php/${php_ver}/fpm/pool.d/www.conf.disabled"
    fi

    cat > "$pool_conf" <<EOF
[nextcloud]
user = www-data
group = www-data

listen = /run/php/php-fpm-nextcloud.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660

; Process manager: dynamic
; Tuned for ~50 concurrent connections with room to grow
pm = dynamic
pm.max_children = 50
pm.start_servers = 10
pm.min_spare_servers = 5
pm.max_spare_servers = 20
pm.max_requests = 500

; Slow log (uncomment to enable)
; slowlog = /var/log/php-fpm-nextcloud-slow.log
; request_slowlog_timeout = 5s

; Environment
env[HOSTNAME] = \$HOSTNAME
env[PATH] = /usr/local/bin:/usr/bin:/bin
env[TMP] = /tmp
env[TMPDIR] = /tmp
env[TEMP] = /tmp

; PHP overrides for this pool
php_admin_value[memory_limit] = 512M
php_admin_value[upload_max_filesize] = 512M
php_admin_value[post_max_size] = 512M
php_admin_value[max_execution_time] = 3600
php_admin_flag[log_errors] = on
php_admin_value[error_log] = /var/log/php-fpm-nextcloud.log
EOF

    systemctl enable "php${php_ver}-fpm"
    systemctl restart "php${php_ver}-fpm"
    log "PHP-FPM pool configured at ${pool_conf}."
}

###############################################################################
# REDIS
###############################################################################

configure_redis() {
    log "Configuring Redis..."
    local redis_conf="/etc/redis/redis.conf"
    if [[ -f "$redis_conf" ]]; then
        # Bind to localhost only
        sed -i 's/^bind .*/bind 127.0.0.1 ::1/' "$redis_conf"
        # Disable protected-mode (we bind to localhost anyway)
        sed -i 's/^protected-mode yes/protected-mode no/' "$redis_conf"
        # LRU eviction policy
        if grep -q '^maxmemory-policy' "$redis_conf"; then
            sed -i 's/^maxmemory-policy.*/maxmemory-policy allkeys-lru/' "$redis_conf"
        else
            echo "maxmemory-policy allkeys-lru" >> "$redis_conf"
        fi
    else
        warn "Redis config not found. Skipping Redis tuning."
    fi

    systemctl enable redis-server
    systemctl restart redis-server
    log "Redis configured (localhost only)."
}

###############################################################################
# DATABASE
###############################################################################

setup_postgresql() {
    log "Installing PostgreSQL..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        postgresql postgresql-contrib php-pgsql

    systemctl enable postgresql
    systemctl start postgresql

    log "Creating PostgreSQL role and database..."
    sudo -u postgres psql <<EOF
DO
\$do\$
BEGIN
   IF NOT EXISTS (
      SELECT FROM pg_catalog.pg_roles WHERE rolname = '${db_user}'
   ) THEN
      CREATE ROLE ${db_user} LOGIN PASSWORD '${db_pass}';
   END IF;
END
\$do\$;

SELECT 'CREATE DATABASE ${db_name} OWNER ${db_user}'
WHERE NOT EXISTS (
    SELECT FROM pg_database WHERE datname = '${db_name}'
)\gexec

ALTER DATABASE ${db_name} SET bytea_output = 'escape';
EOF

    log "PostgreSQL: database '${db_name}', user '${db_user}' created."
}

setup_mariadb() {
    log "Installing MariaDB..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        mariadb-server php-mysql

    systemctl enable mariadb
    systemctl start mariadb

    # Bind to localhost only
    local mariadb_conf="/etc/mysql/mariadb.conf.d/50-server.cnf"
    if [[ -f "$mariadb_conf" ]]; then
        if grep -q '^bind-address' "$mariadb_conf"; then
            sed -i 's/^bind-address.*/bind-address = 127.0.0.1/' "$mariadb_conf"
        else
            echo "bind-address = 127.0.0.1" >> "$mariadb_conf"
        fi
    fi
    systemctl restart mariadb

    log "Creating MariaDB database and user..."
    mariadb <<EOF
CREATE DATABASE IF NOT EXISTS \`${db_name}\`
    CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '${db_user}'@'localhost' IDENTIFIED BY '${db_pass}';
GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${db_user}'@'localhost';
FLUSH PRIVILEGES;
EOF

    log "MariaDB: database '${db_name}', user '${db_user}' created."
}

###############################################################################
# NEXTCLOUD DOWNLOAD
###############################################################################

download_nextcloud() {
    log "Downloading latest Nextcloud..."

    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/nextcloud_install.XXXXXX)"
    cd "$tmp_dir"

    wget -q --show-progress -O nextcloud-latest.tar.bz2 \
        https://download.nextcloud.com/server/releases/latest.tar.bz2
    wget -q -O nextcloud-latest.tar.bz2.sha256 \
        https://download.nextcloud.com/server/releases/latest.tar.bz2.sha256

    log "Verifying checksum..."
    sha256sum -c nextcloud-latest.tar.bz2.sha256 \
        || error_exit "Checksum verification failed. Aborting."

    log "Extracting Nextcloud..."
    tar -xjf nextcloud-latest.tar.bz2

    mv nextcloud "${WEBROOT}"
    chown -R www-data:www-data "${WEBROOT}"
    find "${WEBROOT}/" -type d -exec chmod 750 {} \;
    find "${WEBROOT}/" -type f -exec chmod 640 {} \;

    cd /
    rm -rf "$tmp_dir"
    log "Nextcloud deployed to ${WEBROOT}."
}

###############################################################################
# DATA DIRECTORY
###############################################################################

prepare_data_directory() {
    log "Preparing data directory: ${data_dir}"
    mkdir -p "${data_dir}"
    chown -R www-data:www-data "${data_dir}"
    chmod 750 "${data_dir}"
}

###############################################################################
# APACHE
###############################################################################

configure_apache() {
    log "Configuring Apache (mpm_event + HTTP/2 + PHP-FPM)..."

    # Switch to mpm_event (required for HTTP/2)
    a2dismod mpm_prefork php* 2>/dev/null || true
    a2enmod mpm_event

    # Enable required modules
    a2enmod \
        http2 ssl \
        proxy_fcgi setenvif \
        rewrite headers env dir mime \
        2>/dev/null || true

    # Enable PHP-FPM config
    a2enconf "php${php_ver}-fpm" 2>/dev/null || true

    log "Writing Apache virtual host for ${domain}..."

    cat > /etc/apache2/sites-available/nextcloud.conf <<EOF
# HTTP - redirect to HTTPS (or serve directly if SSL is disabled)
<VirtualHost *:80>
    ServerName ${domain}
    ServerAdmin webmaster@${domain}
    DocumentRoot ${WEBROOT}

    # HTTP/2 hint (effective only over TLS in browsers)
    Protocols h2 http/1.1

    <Directory ${WEBROOT}/>
        Require all granted
        AllowOverride All
        Options FollowSymLinks MultiViews
        <IfModule mod_dav.c>
            Dav off
        </IfModule>
        SetEnv HOME ${WEBROOT}
        SetEnv HTTP_HOME ${WEBROOT}
    </Directory>

    # Route PHP to FPM via Unix socket
    <FilesMatch "\.php$">
        SetHandler "proxy:unix:/run/php/php-fpm-nextcloud.sock|fcgi://localhost"
    </FilesMatch>

    <IfModule mod_headers.c>
        Header always set Referrer-Policy "no-referrer"
        Header always set X-Content-Type-Options "nosniff"
        Header always set X-Frame-Options "SAMEORIGIN"
        Header always set X-XSS-Protection "1; mode=block"
        Header always set X-Robots-Tag "none"
        Header always set X-Download-Options "noopen"
        Header always set X-Permitted-Cross-Domain-Policies "none"
    </IfModule>

    ErrorLog \${APACHE_LOG_DIR}/nextcloud_error.log
    CustomLog \${APACHE_LOG_DIR}/nextcloud_access.log combined
</VirtualHost>
EOF

    a2dissite 000-default.conf 2>/dev/null || true
    a2ensite nextcloud.conf
    systemctl reload apache2
    log "Apache virtual host configured."
}

###############################################################################
# LET'S ENCRYPT
###############################################################################

setup_ssl_certbot() {
    if [[ "$ssl_enabled" != "yes" ]]; then
        log "SSL disabled by user. Skipping certbot."
        return
    fi

    log "Installing Certbot..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        certbot python3-certbot-apache

    log "Requesting Let's Encrypt certificate for ${domain}..."
    certbot --apache \
        -d "${domain}" \
        --non-interactive \
        --agree-tos \
        -m "admin@${domain}" \
        --redirect \
        || error_exit "Certbot failed. Check /var/log/letsencrypt/letsencrypt.log"

    # Add HTTP/2 and HSTS to the SSL vhost created by certbot
    local ssl_vhost="/etc/apache2/sites-available/nextcloud-le-ssl.conf"
    if [[ -f "$ssl_vhost" ]]; then
        # Ensure Protocols line is present
        if ! grep -q "Protocols h2" "$ssl_vhost"; then
            sed -i '/<VirtualHost/a\    Protocols h2 http/1.1' "$ssl_vhost"
        fi
        # Add HSTS (90 days; increase after testing)
        if ! grep -q "Strict-Transport-Security" "$ssl_vhost"; then
            sed -i '/<\/VirtualHost>/i \    Header always set Strict-Transport-Security "max-age=7776000; includeSubDomains"' \
                "$ssl_vhost"
        fi
    fi

    systemctl reload apache2
    log "SSL configured. HSTS and HTTP/2 enabled on HTTPS vhost."

    # Certbot renew cron (in addition to the systemd timer)
    log "Setting up certbot auto-renew cron job..."
    cat > /etc/cron.d/certbot_renew <<EOF
# Certbot certificate renewal - runs daily at 03:17
17 3 * * * root certbot renew --quiet --deploy-hook "systemctl reload apache2"
EOF
    chmod 644 /etc/cron.d/certbot_renew
    log "Certbot renew cron created at /etc/cron.d/certbot_renew."
}

###############################################################################
# NEXTCLOUD OCC INSTALL
###############################################################################

run_occ_install() {
    log "Running Nextcloud CLI installation..."

    cd "${WEBROOT}"

    local db_type_occ
    if [[ "$db_type" == "postgresql" ]]; then
        db_type_occ="pgsql"
    else
        db_type_occ="mysql"
    fi

    sudo -u www-data php occ maintenance:install \
        --database        "${db_type_occ}" \
        --database-host   "localhost" \
        --database-name   "${db_name}" \
        --database-user   "${db_user}" \
        --database-pass   "${db_pass}" \
        --admin-user      "${nc_admin_user}" \
        --admin-pass      "${nc_admin_pass}" \
        --data-dir        "${data_dir}"

    log "Applying Nextcloud system configuration..."

    local nc_url
    if [[ "$ssl_enabled" == "yes" ]]; then
        nc_url="https://${domain}"
    else
        nc_url="http://${domain}"
    fi

    sudo -u www-data php occ config:system:set trusted_domains 0 \
        --value="localhost"
    sudo -u www-data php occ config:system:set trusted_domains 1 \
        --value="${domain}"
    sudo -u www-data php occ config:system:set overwrite.cli.url \
        --value="${nc_url}"
    sudo -u www-data php occ config:system:set htaccess.RewriteBase \
        --value="/"

    # Caching
    sudo -u www-data php occ config:system:set memcache.local \
        --value='\OC\Memcache\APCu'
    sudo -u www-data php occ config:system:set memcache.locking \
        --value='\OC\Memcache\Redis'
    sudo -u www-data php occ config:system:set redis host \
        --value="127.0.0.1"
    sudo -u www-data php occ config:system:set redis port \
        --value="6379" --type=integer

    # Locale / logging
    sudo -u www-data php occ config:system:set logtimezone \
        --value="Europe/Sofia"
    sudo -u www-data php occ config:system:set default_phone_region \
        --value="BG"
    sudo -u www-data php occ config:system:set loglevel \
        --value="2" --type=integer

    # Use system cron
    sudo -u www-data php occ background:cron

    # Update .htaccess
    sudo -u www-data php occ maintenance:update:htaccess

    log "Nextcloud occ installation complete."
}

###############################################################################
# NEXTCLOUD CRON
###############################################################################

configure_nc_cron() {
    log "Configuring Nextcloud system cron..."
    cat > /etc/cron.d/nextcloud <<EOF
# Nextcloud background jobs - every 5 minutes
*/5 * * * * www-data php -f ${WEBROOT}/cron.php >/dev/null 2>&1
EOF
    chmod 644 /etc/cron.d/nextcloud
    log "Nextcloud cron job created at /etc/cron.d/nextcloud."
}

###############################################################################
# COTURN / TURN
###############################################################################

setup_turn_local() {
    log "Installing coturn (local TURN server)..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y coturn

    # Enable coturn daemon
    sed -i 's/^#*TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' \
        /etc/default/coturn 2>/dev/null || \
        echo "TURNSERVER_ENABLED=1" >> /etc/default/coturn

    local public_ip
    public_ip=$(curl -s --max-time 5 https://api.ipify.org || hostname -I | awk '{print $1}')

    log "Detected public IP for coturn: ${public_ip}"

    cat > /etc/turnserver.conf <<EOF
# coturn configuration for Nextcloud Talk
# Generated by Nextcloud install script

listening-port=3478
tls-listening-port=5349

# Bind to public IP
listening-ip=${public_ip}
external-ip=${public_ip}

# Realm (use your Nextcloud domain)
realm=${domain}

# Static auth secret (shared with Nextcloud)
use-auth-secret
static-auth-secret=${turn_secret}

# Security: no TCP relay (UDP only for media)
no-tcp-relay

# Security: deny relay to private/loopback ranges (prevent SSRF)
denied-peer-ip=0.0.0.0-0.255.255.255
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=100.64.0.0-100.127.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.0.0.0-192.0.0.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=198.18.0.0-198.19.255.255
denied-peer-ip=198.51.100.0-198.51.100.255
denied-peer-ip=203.0.113.0-203.0.113.255
denied-peer-ip=240.0.0.0-255.255.255.255
denied-peer-ip=::1
denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff

# Logging
log-file=/var/log/turnserver.log
verbose

# TLS certificates (use Let's Encrypt if available)
$(if [[ "$ssl_enabled" == "yes" ]]; then
    echo "cert=/etc/letsencrypt/live/${domain}/fullchain.pem"
    echo "pkey=/etc/letsencrypt/live/${domain}/privkey.pem"
else
    echo "# cert= (add your TLS cert path here when SSL is enabled)"
    echo "# pkey= (add your TLS key path here when SSL is enabled)"
fi)

# Disable outdated protocols
no-sslv3
no-tlsv1
no-tlsv1_1

# Fingerprint in TURN messages
fingerprint
EOF

    systemctl enable coturn
    systemctl restart coturn
    log "coturn installed and started."

    # Configure Nextcloud Talk
    log "Configuring Nextcloud Talk with local TURN server..."
    cd "${WEBROOT}"

    local turn_url
    if [[ "$ssl_enabled" == "yes" ]]; then
        turn_url="turns:${domain}:5349"
    else
        turn_url="turn:${domain}:3478"
    fi

    sudo -u www-data php occ config:app:set spreed turn_servers \
        --value="[{\"server\":\"${turn_url}\",\"secret\":\"${turn_secret}\",\"protocols\":\"udp,tcp\"}]"

    log "Nextcloud Talk TURN configured: ${turn_url}"
}

setup_turn_remote() {
    log "Configuring Nextcloud Talk with remote TURN server: ${turn_remote_host}..."
    cd "${WEBROOT}"

    local turn_url="turn:${turn_remote_host}"

    sudo -u www-data php occ config:app:set spreed turn_servers \
        --value="[{\"server\":\"${turn_url}\",\"secret\":\"${turn_remote_secret}\",\"protocols\":\"udp,tcp\"}]"

    log "Nextcloud Talk TURN configured (remote): ${turn_url}"
}

configure_turn() {
    case "$turn_mode" in
        local)  setup_turn_local  ;;
        remote) setup_turn_remote ;;
        skip)   log "TURN configuration skipped by user." ;;
    esac
}

###############################################################################
# FIREWALL (iptables)
###############################################################################

configure_iptables() {
    log "Configuring iptables firewall..."

    # Build rules.v4
    cat > /etc/iptables/rules.v4 <<EOF
*filter

# Default policies
:INPUT DROP [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]

# Loopback
-A INPUT -i lo -j ACCEPT

# Established / related connections
-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Drop invalid packets
-A INPUT -m conntrack --ctstate INVALID -j DROP

# SSH (port 22)
-A INPUT -p tcp --dport 22 -m conntrack --ctstate NEW \
    -m limit --limit 6/min --limit-burst 10 -j ACCEPT

# HTTP / HTTPS
-A INPUT -p tcp --dport 80  -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p tcp --dport 443 -m conntrack --ctstate NEW -j ACCEPT

# ICMP (ping) - rate limited
-A INPUT -p icmp --icmp-type echo-request \
    -m limit --limit 10/sec --limit-burst 20 -j ACCEPT
EOF

    # TURN ports (only if local coturn)
    if [[ "$turn_mode" == "local" ]]; then
        cat >> /etc/iptables/rules.v4 <<EOF

# TURN/STUN (coturn)
-A INPUT -p tcp --dport 3478 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p udp --dport 3478 -j ACCEPT
-A INPUT -p tcp --dport 5349 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p udp --dport 5349 -j ACCEPT

# coturn media relay UDP range
-A INPUT -p udp --dport 49152:65535 -j ACCEPT
EOF
    fi

    cat >> /etc/iptables/rules.v4 <<EOF

# Log dropped INPUT (rate limited)
-A INPUT -m limit --limit 5/min -j LOG \
    --log-prefix "iptables-drop-in: " --log-level 7

COMMIT
EOF

    # Build rules.v6
    cat > /etc/iptables/rules.v6 <<EOF
*filter

:INPUT DROP [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]

-A INPUT -i lo -j ACCEPT
-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
-A INPUT -m conntrack --ctstate INVALID -j DROP

# SSH
-A INPUT -p tcp --dport 22 -m conntrack --ctstate NEW \
    -m limit --limit 6/min --limit-burst 10 -j ACCEPT

# HTTP / HTTPS
-A INPUT -p tcp --dport 80  -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p tcp --dport 443 -m conntrack --ctstate NEW -j ACCEPT

# ICMPv6 (required for IPv6 to function correctly)
-A INPUT -p ipv6-icmp -j ACCEPT
EOF

    if [[ "$turn_mode" == "local" ]]; then
        cat >> /etc/iptables/rules.v6 <<EOF

# TURN/STUN (coturn) IPv6
-A INPUT -p tcp --dport 3478 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p udp --dport 3478 -j ACCEPT
-A INPUT -p tcp --dport 5349 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p udp --dport 5349 -j ACCEPT
-A INPUT -p udp --dport 49152:65535 -j ACCEPT
EOF
    fi

    cat >> /etc/iptables/rules.v6 <<EOF

-A INPUT -m limit --limit 5/min -j LOG \
    --log-prefix "ip6tables-drop-in: " --log-level 7

COMMIT
EOF

    # Apply rules
    iptables-restore  < /etc/iptables/rules.v4
    ip6tables-restore < /etc/iptables/rules.v6

    log "iptables rules applied and saved."
}

###############################################################################
# FINAL SUMMARY
###############################################################################

print_summary() {
    local nc_url
    if [[ "$ssl_enabled" == "yes" ]]; then
        nc_url="https://${domain}"
    else
        nc_url="http://${domain}"
    fi

    local turn_info="skipped"
    if [[ "$turn_mode" == "local" ]]; then
        if [[ "$ssl_enabled" == "yes" ]]; then
            turn_info="local coturn @ turns:${domain}:5349"
        else
            turn_info="local coturn @ turn:${domain}:3478"
        fi
    elif [[ "$turn_mode" == "remote" ]]; then
        turn_info="remote @ ${turn_remote_host}"
    fi

    local summary
    summary="$(cat <<EOF

=============================================================
 Nextcloud Installation - COMPLETE
=============================================================
 Access URL:        ${nc_url}
 Data directory:    ${data_dir}
-------------------------------------------------------------
 Admin user:        ${nc_admin_user}
 Admin password:    ${nc_admin_pass}
-------------------------------------------------------------
 Database type:     ${db_type}
 Database name:     ${db_name}
 Database user:     ${db_user}
 Database password: ${db_pass}
-------------------------------------------------------------
 TURN server:       ${turn_info}
$(if [[ "$turn_mode" == "local" ]]; then
    echo " TURN secret:       ${turn_secret}"
fi)
-------------------------------------------------------------
 PHP version:       ${php_ver}
 PHP-FPM pool:      /etc/php/${php_ver}/fpm/pool.d/nextcloud.conf
 Apache vhost:      /etc/apache2/sites-available/nextcloud.conf
 Nextcloud cron:    /etc/cron.d/nextcloud
$(if [[ "$ssl_enabled" == "yes" ]]; then
    echo " Certbot renew:     /etc/cron.d/certbot_renew"
fi)
 Install log:       ${LOG_FILE}
=============================================================
 IMPORTANT: Save these credentials in a secure location!
=============================================================
EOF
)"

    echo "$summary"
    echo "$summary" >> "$LOG_FILE"
}

###############################################################################
# MAIN
###############################################################################

main() {
    # Init log
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"

    log "=== Nextcloud installation started ==="

    check_root
    check_os
    check_existing_nextcloud
    check_port_conflicts

    get_user_input

    install_base_packages
    configure_php_fpm
    configure_redis

    if [[ "$db_type" == "postgresql" ]]; then
        setup_postgresql
    else
        setup_mariadb
    fi

    download_nextcloud
    prepare_data_directory
    configure_apache
    run_occ_install
    configure_nc_cron
    setup_ssl_certbot
    configure_turn
    configure_iptables

    log "=== Installation finished successfully ==="
    print_summary
}

main "$@"
