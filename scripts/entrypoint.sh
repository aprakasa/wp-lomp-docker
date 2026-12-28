#!/bin/bash
set -e

WP_ROOT="/var/www/vhosts/localhost/html"
WP_CLI="wp --path=${WP_ROOT} --allow-root"
SSL_DIR="/usr/local/lsws/conf/vhosts/localhost/ssl"

log() {
    echo "[entrypoint] $*"
}

validate_passwords() {
    # Reject weak default passwords
    if [[ "${WP_ADMIN_PASSWORD}" == "changeme" ]]; then
        log "ERROR: WP_ADMIN_PASSWORD uses default value 'changeme'. Please set a strong password in .env"
        exit 1
    fi
    if [[ "${MYSQL_PASSWORD}" == "secure_password_change_me" ]]; then
        log "ERROR: MYSQL_PASSWORD uses default value. Please set a strong password in .env"
        exit 1
    fi
    if [[ "${MYSQL_ROOT_PASSWORD}" == "root_secure_password_change_me" ]]; then
        log "ERROR: MYSQL_ROOT_PASSWORD uses default value. Please set a strong password in .env"
        exit 1
    fi
}

wait_for_mysql() {
    local max_attempts=30
    local attempt=0
    while [ "$attempt" -lt "$max_attempts" ]; do
        if mysql -u root -p"${MYSQL_ROOT_PASSWORD}" -S /var/run/mysqld/mysqld.sock -e "SELECT 1" &>/dev/null; then
            log "MariaDB is ready"
            return 0
        fi
        attempt=$((attempt + 1))
        log "Waiting for MariaDB... (attempt $attempt/$max_attempts)"
        sleep 2
    done
    log "ERROR: MariaDB did not become ready in time"
    return 1
}

wait_for_redis() {
    local max_attempts=30
    local attempt=0
    while [ "$attempt" -lt "$max_attempts" ]; do
        if [ -S /var/run/redis/redis.sock ]; then
            log "Redis is ready"
            return 0
        fi
        attempt=$((attempt + 1))
        log "Waiting for Redis... (attempt $attempt/$max_attempts)"
        sleep 2
    done
    log "ERROR: Redis did not become ready in time"
    return 1
}

install_wp_cli() {
    if [ ! -f /usr/local/bin/wp ]; then
        log "Installing wp-cli..."
        curl -sS https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar -o /tmp/wp-cli.phar
        EXPECTED_HASH=$(curl -sS https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar.sha512)
        ACTUAL_HASH=$(sha512sum /tmp/wp-cli.phar | awk '{print $1}')
        if [ "${ACTUAL_HASH}" = "${EXPECTED_HASH}" ]; then
            mv /tmp/wp-cli.phar /usr/local/bin/wp
            chmod +x /usr/local/bin/wp
            log "wp-cli installed and verified"
        else
            log "ERROR: wp-cli checksum verification failed"
            log "  Expected: ${EXPECTED_HASH}"
            log "  Actual:   ${ACTUAL_HASH}"
            exit 1
        fi
    fi
}

download_wordpress() {
    if [ ! -f "${WP_ROOT}/wp-load.php" ]; then
        log "Downloading WordPress..."
        mkdir -p "${WP_ROOT}"
        ${WP_CLI} core download --locale=en_US
        chown -R nobody:nogroup "${WP_ROOT}"
    fi
}

generate_wp_config() {
    if [ ! -f "${WP_ROOT}/wp-config.php" ]; then
        log "Generating wp-config.php..."
        ${WP_CLI} config create \
            --dbname="${MYSQL_DATABASE}" \
            --dbuser="${MYSQL_USER}" \
            --dbpass="${MYSQL_PASSWORD}" \
            --dbhost="localhost:/var/run/mysqld/mysqld.sock" \
            --dbprefix="${WORDPRESS_TABLE_PREFIX}" \
            --extra-php <<'EXTRA'
define('WP_DEBUG', false);
define('WP_DEBUG_LOG', false);
define('WP_MEMORY_LIMIT', '256M');
define('WP_MAX_MEMORY_LIMIT', '512M');
define('DISALLOW_FILE_EDIT', true);
define('DISABLE_WP_CRON', true);
if (isset($_SERVER['HTTPS']) && $_SERVER['HTTPS'] === 'on') {
    define('FORCE_SSL_ADMIN', true);
}
EXTRA
        chown nobody:nogroup "${WP_ROOT}/wp-config.php"
    fi
}

install_wordpress() {
    if ! ${WP_CLI} core is-installed 2>/dev/null; then
        log "Installing WordPress..."
        local wp_scheme="http"
        if [ "${SSL}" = "1" ]; then
            wp_scheme="https"
        fi
        ${WP_CLI} core install \
            --url="${wp_scheme}://${DOMAIN}" \
            --title="${WP_SITE_TITLE}" \
            --admin_user="${WP_ADMIN_USER}" \
            --admin_password="${WP_ADMIN_PASSWORD}" \
            --admin_email="${WP_ADMIN_EMAIL}"
        log "WordPress installed successfully"
    fi
}

setup_lscache() {
    if ${WP_CLI} core is-installed 2>/dev/null; then
        if ! ${WP_CLI} plugin is-installed litespeed-cache 2>/dev/null; then
            log "Installing LSCache plugin..."
            ${WP_CLI} plugin install litespeed-cache --activate
        fi
        ${WP_CLI} plugin activate litespeed-cache 2>/dev/null || true
        log "Configuring LSCache Redis object cache..."
        ${WP_CLI} litespeed-option set object-kind 1 || true
        ${WP_CLI} litespeed-option set object-host '/var/run/redis/redis.sock' || true
        ${WP_CLI} litespeed-option set object-port '' || true
        ${WP_CLI} litespeed-option set object-life 360 || true
        ${WP_CLI} litespeed-option set object-persistent 1 || true
        ${WP_CLI} litespeed-option set object-admin 1 || true
        ${WP_CLI} litespeed-option set object 1 || true
        log "LSCache Redis object cache configured"
    fi
}

fix_permissions() {
    log "Fixing WordPress file permissions..."
    find "${WP_ROOT}" -not -user nobody -exec chown nobody:nogroup {} +
}

update_wp_urls_https() {
    if [ "${SSL}" = "1" ] && ${WP_CLI} core is-installed 2>/dev/null; then
        log "Updating WordPress URLs to HTTPS..."
        ${WP_CLI} option update siteurl "https://${DOMAIN}" --allow-root 2>/dev/null || true
        ${WP_CLI} option update home "https://${DOMAIN}" --allow-root 2>/dev/null || true
        ${WP_CLI} search-replace "http://${DOMAIN}" "https://${DOMAIN}" --all-tables --precise --allow-root 2>/dev/null || true
        ${WP_CLI} cache flush --allow-root 2>/dev/null || true
    fi
}

generate_self_signed_cert() {
    if [ ! -s "${SSL_DIR}/ssl.key" ] || [ ! -s "${SSL_DIR}/ssl.crt" ]; then
        log "Generating self-signed SSL certificate..."
        mkdir -p "${SSL_DIR}"
        openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "${SSL_DIR}/ssl.key" \
            -out "${SSL_DIR}/ssl.crt" \
            -subj "/CN=localhost" 2>/dev/null
        chmod 640 "${SSL_DIR}/ssl.key"
        chmod 644 "${SSL_DIR}/ssl.crt"
    fi
}

cert_fingerprint() {
    cat "${SSL_DIR}/ssl.crt" "${SSL_DIR}/ssl.key" 2>/dev/null | sha256sum
}

cert_matches_key() {
    local crt_pub key_pub
    crt_pub="$(openssl x509 -in "${SSL_DIR}/ssl.crt" -noout -pubkey 2>/dev/null)" || return 1
    key_pub="$(openssl pkey -in "${SSL_DIR}/ssl.key" -pubout 2>/dev/null)" || return 1
    [ -n "${crt_pub}" ] && [ "${crt_pub}" = "${key_pub}" ]
}

watch_certificate() {
    # Restart OLS gracefully when the acme-sh sidecar installs a new certificate.
    # $1 is the fingerprint of the certificate OLS was started with.
    local loaded="$1" current
    while sleep 30; do
        current="$(cert_fingerprint)"
        [ "${current}" != "${loaded}" ] || continue
        # Key and certificate are written separately; wait until they match
        cert_matches_key || continue
        log "SSL certificate changed, restarting OpenLiteSpeed gracefully..."
        if /usr/local/lsws/bin/lswsctrl restart; then
            loaded="${current}"
        else
            log "WARNING: OpenLiteSpeed restart failed, will retry"
        fi
    done
}

configure_ols_workers() {
    # Render httpd_config.conf from the read-only template on every start so
    # OLS_WORKERS changes always apply and the host file is never modified.
    local workers="${OLS_WORKERS:-4}"
    local template="/opt/wp-lomp/httpd_config.conf"
    local config_file="/usr/local/lsws/conf/httpd_config.conf"
    if ! [[ "${workers}" =~ ^[1-9][0-9]*$ ]]; then
        log "ERROR: OLS_WORKERS must be a positive integer (got '${workers}')"
        exit 1
    fi
    if [ ! -f "${template}" ]; then
        log "ERROR: OLS config template not found at ${template}"
        exit 1
    fi
    log "Rendering OLS config with ${workers} workers..."
    # Only touch the lsphp extProcessor block (other blocks also have maxConns)
    sed -E '/^extProcessor lsphp\{/,/^\}/{
        s/^([[:space:]]*maxConns[[:space:]]+)[0-9]+/\1'"${workers}"'/
        s/(PHP_LSAPI_CHILDREN=)[0-9]+/\1'"${workers}"'/
    }' "${template}" > "${config_file}"
}

log "Starting entrypoint for domain: ${DOMAIN}"
validate_passwords

install_wp_cli
wait_for_mysql
wait_for_redis
download_wordpress
generate_wp_config
install_wordpress
setup_lscache
fix_permissions
update_wp_urls_https
generate_self_signed_cert
configure_ols_workers

setup_wp_cron() {
    if ! command -v cron &>/dev/null; then
        apt-get update -qq && apt-get install -y -qq cron >/dev/null 2>&1 || true
    fi
    if command -v cron &>/dev/null; then
        echo "*/5 * * * * root wp --path=${WP_ROOT} --allow-root cron event run --due-now 2>/dev/null" > /etc/cron.d/wp-cron
        chmod 0644 /etc/cron.d/wp-cron
        cron
        log "WP-Cron scheduled (every 5 min via cron)"
    else
        log "WARNING: cron not available, WP-Cron will not run"
    fi
}

log "Starting OpenLiteSpeed..."
mkdir -p /var/www/certbot/.well-known/acme-challenge
/watch-htaccess.sh &
watch_certificate "$(cert_fingerprint)" &
setup_wp_cron
/usr/local/lsws/bin/lswsctrl start

shutdown() {
    log "Caught signal, stopping OpenLiteSpeed..."
    /usr/local/lsws/bin/lswsctrl stop
    exit 0
}
trap shutdown SIGTERM SIGINT

sleep 1
OLS_PID=""
if [ -f /usr/local/lsws/logs/httpd.pid ]; then
    OLS_PID="$(cat /usr/local/lsws/logs/httpd.pid 2>/dev/null || echo "")"
fi
if [ -n "${OLS_PID}" ]; then
    while kill -0 "${OLS_PID}" 2>/dev/null; do
        sleep 5
    done
    log "OpenLiteSpeed process exited"
else
    while true; do
        if ! /usr/local/lsws/bin/lswsctrl status 2>/dev/null | grep -q 'litespeed is running'; then
            log "OpenLiteSpeed is not running, exiting"
            break
        fi
        sleep 5
    done
fi
