#!/usr/bin/env bash
# ==============================================================================
# Zawra Browser — XDG Desktop Entry Installer
#
# Installs ~/.local/share/applications/zawra.desktop pointing to run-zawra.sh %u
# and refreshes the desktop database on a best-effort basis.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUN_SCRIPT="${ZAWRA_RUN_SH:-}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] [PATH_TO_RUN_ZAWRA_SH]

Install an XDG desktop entry for Zawra Browser.

Options:
  --exec <path>     Path to run-zawra.sh (default: auto-detected next to script or repo root)
  -h, --help        Show this help message and exit
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --exec)
            [[ $# -ge 2 ]] || { echo "Error: --exec requires a path argument" >&2; exit 1; }
            RUN_SCRIPT="$2"
            shift 2
            ;;
        --exec=*)
            RUN_SCRIPT="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "Error: unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            RUN_SCRIPT="$1"
            shift
            ;;
    esac
done

if [[ -z "${RUN_SCRIPT}" ]]; then
    if [[ -f "${SCRIPT_DIR}/run-zawra.sh" ]]; then
        RUN_SCRIPT="${SCRIPT_DIR}/run-zawra.sh"
    else
        RUN_SCRIPT="${ROOT_DIR}/run-zawra.sh"
    fi
fi

if [[ "${RUN_SCRIPT}" != /* ]]; then
    RUN_SCRIPT="$(pwd)/${RUN_SCRIPT}"
fi

if [[ ! -e "${RUN_SCRIPT}" ]]; then
    echo "Warning: launcher script not found at ${RUN_SCRIPT}; installing desktop entry anyway." >&2
fi

DATA_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}"
APPS_DIR="${DATA_HOME}/applications"
DESKTOP_FILE="${APPS_DIR}/zawra.desktop"

mkdir -p "${APPS_DIR}"

cat > "${DESKTOP_FILE}" <<EOF
[Desktop Entry]
Type=Application
Name=Zawra Browser
Comment=Lightweight WPE WebKit browser
Exec="${RUN_SCRIPT}" %u
Terminal=false
Categories=Network;WebBrowser;
MimeType=text/html;text/xml;application/xhtml+xml;x-scheme-handler/http;x-scheme-handler/https;application/pdf;
StartupNotify=true
EOF

chmod 0644 "${DESKTOP_FILE}"

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${APPS_DIR}" >/dev/null 2>&1 || true
fi

echo "Installed desktop entry: ${DESKTOP_FILE}"
echo "Exec target: ${RUN_SCRIPT} %u"
