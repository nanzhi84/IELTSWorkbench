#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${CERT_NAME:-IELTSWorkbench Local Dev}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
VALID_DAYS="${VALID_DAYS:-3650}"
CHECK_ONLY=0
SKIP_TRUST=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--cert-name <name>] [--keychain <path>] [--days <N>] [--check] [--no-trust]

Idempotently provisions a local self-signed Code Signing certificate in the macOS login keychain
so rebuilding dist/IELTSWorkbench.app preserves macOS TCC microphone permissions.

Options:
  --cert-name <name>  Certificate Common Name (default: "${CERT_NAME}")
  --keychain <path>   Target keychain path (default: "${KEYCHAIN}")
  --days <N>          Validity period in days (default: ${VALID_DAYS})
  --check             Check whether a valid code signing identity already exists (exit 0/1)
  --no-trust          Skip 'security add-trusted-cert' and partition-list setup (non-interactive safe)
  -h, --help          Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --cert-name) CERT_NAME="${2:?Missing value for --cert-name}"; shift 2 ;;
        --keychain) KEYCHAIN="${2:?Missing value for --keychain}"; shift 2 ;;
        --days) VALID_DAYS="${2:?Missing value for --days}"; shift 2 ;;
        --check) CHECK_ONLY=1; shift ;;
        --no-trust) SKIP_TRUST=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: Local macOS code signing setup requires macOS (Darwin)." >&2
    exit 1
fi

has_valid_identity() {
    security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""
}

has_any_identity() {
    security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""
}

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    if has_valid_identity; then
        echo "OK: Valid code signing identity '${CERT_NAME}' found in ${KEYCHAIN}."
        exit 0
    fi
    if has_any_identity; then
        echo "UNTRUSTED: Identity '${CERT_NAME}' exists in ${KEYCHAIN} but is not yet marked trusted for Code Signing." >&2
        exit 1
    fi
    echo "MISSING: Code signing identity '${CERT_NAME}' not found in ${KEYCHAIN}." >&2
    exit 1
fi

if has_valid_identity; then
    echo "==> Valid code signing identity '${CERT_NAME}' already exists in ${KEYCHAIN}; nothing to do."
    exit 0
fi

[[ -f "$KEYCHAIN" ]] || { echo "Error: Keychain not found at ${KEYCHAIN}" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

CERT_PEM="$TMP_DIR/codesign.crt.pem"
KEY_PEM="$TMP_DIR/codesign.key.pem"
P12_FILE="$TMP_DIR/codesign.p12"
PASS_FILE="$TMP_DIR/codesign.pass"
OPENSSL_CNF="$TMP_DIR/openssl.cnf"

escape_security_arg() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//\"/\\\"}"
    printf '"%s"' "$val"
}

if has_any_identity; then
    echo "==> Identity '${CERT_NAME}' already imported in ${KEYCHAIN}; exporting certificate to complete trust setup..."
    security find-certificate -c "$CERT_NAME" -p "$KEYCHAIN" > "$CERT_PEM"
else
    echo "==> Generating 10-year self-signed Code Signing certificate '${CERT_NAME}'..."
    cat > "$OPENSSL_CNF" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = ${CERT_NAME}
O  = IELTSWorkbench Local

[ v3_codesign ]
basicConstraints       = critical,CA:FALSE
keyUsage               = critical,digitalSignature
extendedKeyUsage       = critical,codeSigning
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always
EOF

    /usr/bin/openssl req -x509 \
        -newkey rsa:2048 -sha256 -nodes \
        -days "$VALID_DAYS" \
        -config "$OPENSSL_CNF" \
        -keyout "$KEY_PEM" \
        -out "$CERT_PEM" 2>/dev/null

    P12_PASS="$(/usr/bin/openssl rand -hex 16)"
    (
        umask 077
        printf '%s\n' "$P12_PASS" > "$PASS_FILE"
    )
    chmod 600 "$PASS_FILE"
    /usr/bin/openssl pkcs12 -export \
        -inkey "$KEY_PEM" \
        -in "$CERT_PEM" \
        -out "$P12_FILE" \
        -name "$CERT_NAME" \
        -passout "file:${PASS_FILE}"
    rm -f "$PASS_FILE"

    echo "==> Importing '${CERT_NAME}' into ${KEYCHAIN} (authorizing /usr/bin/codesign)..."
    P12_FILE_QUOTED="$(escape_security_arg "$P12_FILE")"
    KEYCHAIN_QUOTED="$(escape_security_arg "$KEYCHAIN")"
    P12_PASS_QUOTED="$(escape_security_arg "$P12_PASS")"
    printf '%s\n' "import ${P12_FILE_QUOTED} -k ${KEYCHAIN_QUOTED} -P ${P12_PASS_QUOTED} -T /usr/bin/codesign -T /usr/bin/security" \
        | security -i >/dev/null
    unset P12_PASS P12_PASS_QUOTED
fi

if [[ "$SKIP_TRUST" -eq 0 ]]; then
    if [[ -t 0 ]]; then
        echo "==> Marking '${CERT_NAME}' trusted for Code Signing in ${KEYCHAIN} (macOS will ask to confirm)..."
        if ! security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$CERT_PEM"; then
            echo "Warning: Could not set Code Signing trust automatically." >&2
        fi
        echo "==> Optional: authorize non-interactive 'codesign' key partition access (macOS 'security' will prompt for your login keychain password directly):"
        read -r -p "    Configure key partition list now? [y/N]: " SET_PARTITION || true
        case "${SET_PARTITION:-}" in
            [yY]|[yY][eE][sS])
                security set-key-partition-list -S apple-tool:,apple:,codesign: -s "$KEYCHAIN" >/dev/null || \
                    echo "Warning: set-key-partition-list failed; click 'Always Allow' once when macOS prompts during build_app.sh." >&2
                ;;
        esac
    else
        echo "==> Non-interactive shell detected; skipping GUI trust prompt (security add-trusted-cert)."
    fi
fi

if has_valid_identity; then
    echo "==> Ready: '${CERT_NAME}' is valid for Code Signing:"
    security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"${CERT_NAME}\"" || true
    exit 0
fi

if has_any_identity; then
    echo "==> Certificate '${CERT_NAME}' is imported in ${KEYCHAIN}, awaiting macOS interactive trust approval."
    echo "    Run once in an interactive macOS Terminal:"
    echo "      bash app/scripts/setup_local_codesign.sh"
    echo "    (Or 1-liner to trust the imported cert directly):"
    echo "      tmp=\$(mktemp /tmp/ielts-codesign-XXXX.cer) && security find-certificate -c \"${CERT_NAME}\" -p \"${KEYCHAIN}\" > \"\$tmp\" && security add-trusted-cert -r trustRoot -p codeSign -k \"${KEYCHAIN}\" \"\$tmp\" && rm -f \"\$tmp\""
    exit 0
fi

echo "Error: Failed to locate '${CERT_NAME}' in ${KEYCHAIN} after import." >&2
exit 1
