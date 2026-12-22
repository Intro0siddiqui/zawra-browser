#!/usr/bin/env bash
set -euo pipefail

PROFILE_DIR="${ZAWRA_PROFILE_DIR:-$HOME/.zawra}"
ADBLOCK_DIR="${PROFILE_DIR}/adblock"
MAX_FILESIZE=16777216

mkdir -p "${ADBLOCK_DIR}"

LISTS=(
    "easylist.txt|https://easylist.to/easylist/easylist.txt"
    "easyprivacy.txt|https://easylist.to/easylist/easyprivacy.txt"
)

updated=0
unchanged=0
failed=0

fetch_list() {
    local name="$1"
    local url="$2"
    local dest="${ADBLOCK_DIR}/${name}"
    local tmp

    tmp="$(mktemp "${ADBLOCK_DIR}/.${name}.XXXXXX")"
    trap 'rm -f "${tmp:-}"' RETURN

    local curl_args=(
        -fsSL
        --max-filesize "${MAX_FILESIZE}"
        -o "${tmp}"
    )

    if [[ -f "${dest}" ]]; then
        curl_args+=(-z "${dest}")
    fi

    if curl "${curl_args[@]}" "${url}"; then
        if [[ -s "${tmp}" ]]; then
            mv -f "${tmp}" "${dest}"
            updated=$((updated + 1))
            printf 'updated:   %s -> %s (%s bytes)\n' "${name}" "${dest}" "$(wc -c < "${dest}" | tr -d ' ')"
        else
            rm -f "${tmp}"
            unchanged=$((unchanged + 1))
            printf 'unchanged: %s (not modified)\n' "${name}"
        fi
    else
        rm -f "${tmp}"
        failed=$((failed + 1))
        printf 'failed:    %s (%s)\n' "${name}" "${url}" >&2
    fi
}

for entry in "${LISTS[@]}"; do
    name="${entry%%|*}"
    url="${entry#*|}"
    fetch_list "${name}" "${url}"
done

printf 'Summary: %d updated, %d unchanged, %d failed (dir: %s)\n' \
    "${updated}" "${unchanged}" "${failed}" "${ADBLOCK_DIR}"

if [[ "${failed}" -gt 0 ]]; then
    exit 1
fi
