#!/bin/sh
set -eu

DOMAIN="${DOMAIN:-localhost}"
SSL="${SSL:-0}"
SSL_STAGING="${SSL_STAGING:-0}"
EMAIL="${EMAIL:-}"
SSL_DIR="/ssl"
WEBROOT="/webroot"
ACME_HOME="/acme.sh"

# All Let's Encrypt staging issuers carry a "(STAGING)" prefix
is_staging_cert() {
    openssl x509 -in "$1" -noout -issuer 2>/dev/null | grep -qF "(STAGING)"
}

cert_covers_domain() {
    openssl x509 -in "$1" -noout -checkhost "${DOMAIN}" 2>/dev/null | grep -q "does match"
}

if [ "${SSL}" != "1" ]; then
    echo "[acme-sh] SSL is disabled, sleeping."
    exec sleep infinity
fi

if [ -z "${DOMAIN}" ] || [ "${DOMAIN}" = "localhost" ]; then
    echo "[acme-sh] ERROR: DOMAIN must be set to a real domain name (not localhost)"
    exit 1
fi

if [ -z "${EMAIL}" ]; then
    echo "[acme-sh] ERROR: EMAIL must be set for Let's Encrypt registration"
    exit 1
fi

mkdir -p "${SSL_DIR}"

if cert_covers_domain "${SSL_DIR}/ssl.crt"; then
    if [ "${SSL_STAGING}" != "1" ] && is_staging_cert "${SSL_DIR}/ssl.crt"; then
        echo "[acme-sh] Replacing the staging certificate with a production one"
    else
        echo "[acme-sh] Certificate already exists for ${DOMAIN}"
        echo "[acme-sh] Starting acme.sh daemon for auto-renewal..."
        exec /entry.sh daemon
    fi
fi

# acme.sh skips issuing while its stored certificate is still valid, even if
# that one came from staging, so drop it first
if [ "${SSL_STAGING}" != "1" ] && is_staging_cert "${ACME_HOME}/${DOMAIN}_ecc/${DOMAIN}.cer"; then
    rm -rf "${ACME_HOME:?}/${DOMAIN}_ecc"
fi

echo "[acme-sh] Obtaining SSL certificate for ${DOMAIN}..."

ACME_ARGS="--webroot ${WEBROOT} -d ${DOMAIN} --keylength ec-384"

if [ "${SSL_STAGING}" = "1" ]; then
    ACME_ARGS="${ACME_ARGS} --staging"
fi

acme.sh --register-account -m "${EMAIL}"
acme.sh --set-default-ca --server letsencrypt

# Exit code 2 means acme.sh already holds a valid certificate: just install it
rc=0
acme.sh --issue ${ACME_ARGS} || rc=$?
if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 2 ]; then
    echo "[acme-sh] Failed to obtain certificate, cleaning up and sleeping 1h before retry"
    acme.sh --remove -d "${DOMAIN}" --ecc 2>/dev/null || true
    rm -rf "${ACME_HOME:?}/${DOMAIN}_ecc" 2>/dev/null || true
    exec sleep 3600
fi

# No reload command: the OLS container watches these files and restarts itself
acme.sh --install-cert -d "${DOMAIN}" --ecc \
    --fullchain-file "${SSL_DIR}/ssl.crt" \
    --key-file "${SSL_DIR}/ssl.key"

chmod 640 "${SSL_DIR}/ssl.key" 2>/dev/null || true
chmod 644 "${SSL_DIR}/ssl.crt" 2>/dev/null || true

# Stop renewing previous domains, or their renewals would overwrite this certificate
for conf in "${ACME_HOME}"/*_ecc/*.conf; do
    old_domain="$(basename "${conf}" .conf)"
    if [ "${old_domain}" != "${DOMAIN}" ] && grep -qF "'${SSL_DIR}/ssl.crt'" "${conf}" 2>/dev/null; then
        echo "[acme-sh] Stopping renewal for previous domain ${old_domain}"
        acme.sh --remove -d "${old_domain}" --ecc || true
    fi
done

echo "[acme-sh] Certificate obtained successfully"
echo "[acme-sh] Starting acme.sh daemon for auto-renewal..."
exec /entry.sh daemon
