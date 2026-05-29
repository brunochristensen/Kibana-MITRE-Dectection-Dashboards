#!/usr/bin/env bash
# import-kibana-dashboards.sh
# Bash equivalent of Import-KibanaDashboards.ps1
#
# Requires: bash 4+, curl
# Works on: Linux, macOS (with homebrew bash), WSL, Git Bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DASHBOARDS_DIR="${SCRIPT_DIR}/dashboards"
MASTER_FILE="${DASHBOARDS_DIR}/MITRE-ATTACK-Master-Overview.ndjson"

KIBANA_URL="http://localhost:5601"
KIBANA_USER=""
KIBANA_PASS=""
API_KEY=""
OVERWRITE="true"

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: import-kibana-dashboards.sh [OPTIONS]

Import MITRE ATT&CK detection dashboards into Kibana.

OPTIONS:
  -u, --url URL          Kibana URL (default: http://localhost:5601)
  -n, --user USERNAME    Basic auth username
  -p, --pass PASSWORD    Basic auth password
  -k, --api-key KEY      API key, base64 encoded (takes precedence over user/pass)
  -d, --dir DIR          Dashboards directory (default: <script dir>/dashboards)
  --no-overwrite         Do not overwrite existing saved objects
  -h, --help             Show this help message

EXAMPLES:
  ./import-kibana-dashboards.sh -u http://kibana:5601 -n elastic -p changeme
  ./import-kibana-dashboards.sh --url https://kibana.corp.local:5601 --api-key "base64key=="
  ./import-kibana-dashboards.sh --no-overwrite
EOF
    exit 0
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--url)         KIBANA_URL="$2";        shift 2 ;;
        -n|--user)        KIBANA_USER="$2";       shift 2 ;;
        -p|--pass)        KIBANA_PASS="$2";       shift 2 ;;
        -k|--api-key)     API_KEY="$2";           shift 2 ;;
        -d|--dir)         DASHBOARDS_DIR="$2"
                          MASTER_FILE="${DASHBOARDS_DIR}/MITRE-ATTACK-Master-Overview.ndjson"
                          shift 2 ;;
        --no-overwrite)   OVERWRITE="false";      shift ;;
        -h|--help)        usage ;;
        *)                echo "Unknown option: $1" >&2; usage ;;
    esac
done

# ---------------------------------------------------------------------------
# Build reusable curl auth args
# ---------------------------------------------------------------------------
AUTH_ARGS=()
if [[ -n "${API_KEY}" ]]; then
    AUTH_ARGS+=(-H "Authorization: ApiKey ${API_KEY}")
elif [[ -n "${KIBANA_USER}" ]]; then
    AUTH_ARGS+=(-u "${KIBANA_USER}:${KIBANA_PASS}")
fi

# ---------------------------------------------------------------------------
# import_file <path>
# Sends one NDJSON file to the Kibana import endpoint.
# Prints a one-line result and returns 0 (OK), 1 (PARTIAL), or 2 (ERROR).
# ---------------------------------------------------------------------------
RESP_TMP="$(mktemp)"
trap 'rm -f "${RESP_TMP}"' EXIT

import_file() {
    local file="$1"
    local fname
    fname="$(basename "${file}")"
    local url="${KIBANA_URL}/api/saved_objects/_import?overwrite=${OVERWRITE}"

    local http_code
    http_code=$(curl -s \
        -o "${RESP_TMP}" \
        -w "%{http_code}" \
        -X POST "${url}" \
        -H "kbn-xsrf: true" \
        "${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"}" \
        -F "file=@${file};type=application/ndjson")

    local body
    body=$(cat "${RESP_TMP}" 2>/dev/null || echo '{}')

    if [[ "${http_code}" -ge 200 && "${http_code}" -lt 300 ]]; then
        if echo "${body}" | grep -q '"success":true'; then
            local count
            count=$(echo "${body}" | grep -o '"successCount":[0-9]*' | grep -o '[0-9]*$' || echo "?")
            printf '[OK]     %-60s  (%s objects)\n' "${fname}" "${count}"
            return 0
        else
            # Partial — some objects failed to import
            local err_types
            err_types=$(echo "${body}" | grep -o '"type":"[^"]*"' | sed 's/"type":"//;s/"//' | head -3 | tr '\n' ',' | sed 's/,$//')
            printf '[WARN]   %-60s  errors: %s\n' "${fname}" "${err_types:-unknown}"
            return 1
        fi
    else
        local err_msg
        err_msg=$(echo "${body}" | grep -o '"message":"[^"]*"' | sed 's/"message":"//;s/"//' | head -1 || echo "HTTP ${http_code}")
        printf '[FAIL]   %-60s  %s\n' "${fname}" "${err_msg}"
        return 2
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if [[ ! -d "${DASHBOARDS_DIR}" ]]; then
    echo "Error: dashboards directory not found: ${DASHBOARDS_DIR}" >&2
    exit 1
fi

# Collect individual detection files sorted by path, master overview last
mapfile -t DETECTION_FILES < <(
    find "${DASHBOARDS_DIR}" -name "*.ndjson" \
        ! -name "$(basename "${MASTER_FILE}")" \
        | sort
)

HAS_MASTER=0
[[ -f "${MASTER_FILE}" ]] && HAS_MASTER=1

TOTAL=$(( ${#DETECTION_FILES[@]} + HAS_MASTER ))

echo ""
echo "Kibana MITRE ATT&CK Dashboard Importer"
echo "======================================="
echo "Target    : ${KIBANA_URL}"
echo "Files     : ${TOTAL} NDJSON files"
echo "Overwrite : ${OVERWRITE}"
echo ""

ok=0; partial=0; failed=0; counter=0

for file in "${DETECTION_FILES[@]}"; do
    (( counter++ )) || true
    printf '[%4d/%4d] ' "${counter}" "${TOTAL}"

    set +e
    import_file "${file}"
    rc=$?
    set -e

    case $rc in
        0) (( ok++      )) || true ;;
        1) (( partial++ )) || true ;;
        *) (( failed++  )) || true ;;
    esac
done

# Import master overview last so all referenced dashboards already exist
if [[ "${HAS_MASTER}" -eq 1 ]]; then
    (( counter++ )) || true
    printf '[%4d/%4d] ' "${counter}" "${TOTAL}"

    set +e
    import_file "${MASTER_FILE}"
    rc=$?
    set -e

    case $rc in
        0) (( ok++      )) || true; echo "           ^^^ Master Overview" ;;
        1) (( partial++ )) || true; echo "           ^^^ Master Overview (partial)" ;;
        *) (( failed++  )) || true ;;
    esac
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "Import complete"
echo "---------------"
echo "  Succeeded : ${ok}"
echo "  Partial   : ${partial}"
echo "  Failed    : ${failed}"
echo ""
echo "Open Kibana at : ${KIBANA_URL}/app/dashboards"
echo "Master Overview: ${KIBANA_URL}/app/dashboards#/view/mitre-attack-master-overview"

[[ "${failed}" -gt 0 ]] && exit 1 || exit 0
