#!/usr/bin/env bash
# ==============================================================================
# Zawra Browser — Portable Linux x86_64 Release Packager
#
# Packages a self-contained tarball (zawra-linux-x86_64.tar.gz) bundling the
# zawra binary, WebKit WPE helper processes, resources, project shared libs,
# and host runtime dependencies (including glibc and ld-linux-x86-64.so.2) so
# normal and --headless runs work across Linux distributions (including older
# glibc targets such as Debian 12 / glibc 2.36).
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

OUT_TARBALL="${ROOT_DIR}/zawra-linux-x86_64.tar.gz"
WEBKIT_DIR="${ZAWRA_WEBKIT_BUILD_DIR:-}"
ZAWRA_BIN=""
BUNDLE_NAME="zawra-linux-x86_64"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Package a portable Linux x86_64 release bundle for Zawra Browser.

Options:
  --out <tarball>       Output .tar.gz path (default: ./zawra-linux-x86_64.tar.gz)
  --webkit-dir <dir>    WebKit WPE build directory (default: \$ZAWRA_WEBKIT_BUILD_DIR
                        or auto-detected from repo/workspace)
  --bin <path>          Path to zawra binary (default: target/release/zawra)
  -h, --help            Show this help message and exit
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out)
            [[ $# -ge 2 ]] || { echo "Error: --out requires a path argument" >&2; exit 1; }
            OUT_TARBALL="$2"
            shift 2
            ;;
        --out=*)
            OUT_TARBALL="${1#*=}"
            shift
            ;;
        --webkit-dir)
            [[ $# -ge 2 ]] || { echo "Error: --webkit-dir requires a directory argument" >&2; exit 1; }
            WEBKIT_DIR="$2"
            shift 2
            ;;
        --webkit-dir=*)
            WEBKIT_DIR="${1#*=}"
            shift
            ;;
        --bin)
            [[ $# -ge 2 ]] || { echo "Error: --bin requires a path argument" >&2; exit 1; }
            ZAWRA_BIN="$2"
            shift 2
            ;;
        --bin=*)
            ZAWRA_BIN="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# Resolve relative --out path against caller's working directory
if [[ "${OUT_TARBALL}" != /* ]]; then
    OUT_TARBALL="$(pwd)/${OUT_TARBALL}"
fi

# ------------------------------------------------------------------------------
# 1. Locate zawra binary
# ------------------------------------------------------------------------------
if [[ -z "${ZAWRA_BIN}" ]]; then
    if [[ -x "${ROOT_DIR}/target/release/zawra" ]]; then
        ZAWRA_BIN="${ROOT_DIR}/target/release/zawra"
    elif [[ -x "${ROOT_DIR}/target/debug/zawra" ]]; then
        ZAWRA_BIN="${ROOT_DIR}/target/debug/zawra"
        echo "Warning: target/release/zawra not found; using debug build ${ZAWRA_BIN}" >&2
    else
        echo "Error: zawra binary not found at ${ROOT_DIR}/target/release/zawra" >&2
        echo "Build it first with: ./tools/build.sh" >&2
        exit 1
    fi
elif [[ ! -x "${ZAWRA_BIN}" ]]; then
    echo "Error: specified --bin is not an executable file: ${ZAWRA_BIN}" >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# 2. Auto-detect WebKit WPE build directory
# ------------------------------------------------------------------------------
detect_webkit_dir() {
    local candidates=()

    if [[ -n "${WEBKIT_DIR}" ]]; then
        candidates+=("${WEBKIT_DIR}")
    fi
    if [[ -n "${WPE_PATH:-}" ]]; then
        if [[ -f "${WPE_PATH}" ]]; then
            candidates+=("$(dirname "$(dirname "${WPE_PATH}")")")
        elif [[ -d "${WPE_PATH}" ]]; then
            candidates+=("$(dirname "${WPE_PATH}")" "${WPE_PATH}")
        fi
    fi

    candidates+=(
        "${ROOT_DIR}/webkit/build"
        "/home/intro/spectre-enviroment/browser/zawra-browser/webkit/build"
        "/home/intro/spectre-enviroment/browser/zawra-browser-znet-e2e/webkit/build"
    )

    local dir
    for dir in "${candidates[@]}"; do
        [[ -n "${dir}" ]] || continue
        if [[ -d "${dir}/lib" ]] && compgen -G "${dir}/lib/libWPEWebKit-2.0.so*" >/dev/null 2>&1; then
            printf '%s\n' "${dir}"
            return 0
        fi
    done

    return 1
}

if [[ -n "${WEBKIT_DIR}" ]]; then
    if [[ ! -d "${WEBKIT_DIR}" ]]; then
        echo "Error: specified --webkit-dir does not exist: ${WEBKIT_DIR}" >&2
        exit 1
    fi
    WEBKIT_DIR="$(cd "${WEBKIT_DIR}" && pwd)"
else
    if ! WEBKIT_DIR="$(detect_webkit_dir)"; then
        echo "Error: could not locate WebKit WPE build directory containing lib/libWPEWebKit-2.0.so*" >&2
        echo "Set ZAWRA_WEBKIT_BUILD_DIR or pass --webkit-dir <dir>." >&2
        exit 1
    fi
fi

echo "==> Packaging Zawra Browser portable Linux x86_64 release"
echo "    Binary:     ${ZAWRA_BIN}"
echo "    WebKit dir: ${WEBKIT_DIR}"
echo "    Output:     ${OUT_TARBALL}"

# ------------------------------------------------------------------------------
# 3. Create staging layout
# ------------------------------------------------------------------------------
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/zawra-release.XXXXXX")"
cleanup() {
    rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

STAGE_DIR="${TMP_ROOT}/${BUNDLE_NAME}"
BIN_DIR="${STAGE_DIR}/bin"
LIB_DIR="${STAGE_DIR}/lib"
GLIBC_DIR="${LIB_DIR}/glibc"
mkdir -p "${BIN_DIR}" "${LIB_DIR}" "${GLIBC_DIR}"

# Track copied real library files and BFS queue of host ELF paths for ldd
declare -A COPIED_REAL_LIBS=()
declare -A SCANNED_ELFS=()
declare -a LDD_QUEUE=()

# Isolate glibc and the dynamic loader into lib/glibc/ so host-loader mode
# (ZAWRA_USE_HOST_LOADER=1) never loads the bundled libc.so.6 via LD_LIBRARY_PATH.
is_glibc_lib() {
    case "$1" in
        ld-linux-x86-64.so.2|ld-linux-x86-64.so.*|ld-*.so|\
        libc.so.6|libc-*.so|\
        libm.so.6|libm-*.so|\
        libpthread.so.0|libpthread-*.so|\
        libdl.so.2|libdl-*.so|\
        librt.so.1|librt-*.so|\
        libresolv.so.2|libresolv-*.so|\
        libnss_*.so*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Copy a shared library into lib/ (or lib/glibc/ for glibc/loader libs),
# preserving SONAME/symlink without duplicating large target binaries
# (e.g. libWPEWebKit-2.0.so -> libWPEWebKit-2.0.so.2.x.y).
copy_lib_entry() {
    local src_path="$1"
    local link_name="${2:-$(basename "${src_path}")}"

    [[ -e "${src_path}" ]] || return 0

    local real_path real_base dest_dir
    real_path="$(readlink -f "${src_path}")"
    [[ -f "${real_path}" ]] || return 0
    real_base="$(basename "${real_path}")"

    if is_glibc_lib "${link_name}" || is_glibc_lib "${real_base}"; then
        dest_dir="${GLIBC_DIR}"
    else
        dest_dir="${LIB_DIR}"
    fi

    if [[ -z "${COPIED_REAL_LIBS["${dest_dir}/${real_base}"]+x}" ]]; then
        cp -f "${real_path}" "${dest_dir}/${real_base}"
        chmod u+rw,go+r "${dest_dir}/${real_base}"
        COPIED_REAL_LIBS["${dest_dir}/${real_base}"]=1
        LDD_QUEUE+=("${real_path}")
    fi

    if [[ "${link_name}" != "${real_base}" ]]; then
        ln -sfn "${real_base}" "${dest_dir}/${link_name}"
    fi
}

# Write a POSIX /bin/sh trampoline for WebKit helper binaries so child processes
# spawned via WEBKIT_EXEC_PATH also run under the bundled dynamic loader + glibc.
install_helper_binary() {
    local src_bin="$1"
    local name
    name="$(basename "${src_bin}")"

    cp -fL "${src_bin}" "${BIN_DIR}/.${name}.bin"
    chmod 0755 "${BIN_DIR}/.${name}.bin"
    LDD_QUEUE+=("$(readlink -f "${src_bin}")")

    cat > "${BIN_DIR}/${name}" <<EOF
#!/bin/sh
set -eu
SCRIPT_DIR="\$(CDPATH= cd -- "\$(dirname -- "\$0")" && pwd)"
DIR="\$(dirname -- "\${SCRIPT_DIR}")"
LOADER="\${DIR}/lib/ld-linux-x86-64.so.2"
if [ ! -x "\${LOADER}" ]; then
    LOADER="\${DIR}/lib/glibc/ld-linux-x86-64.so.2"
fi
export WEBKIT_EXEC_PATH="\${WEBKIT_EXEC_PATH:-\${DIR}/bin}"
export WEBKIT_INJECTED_BUNDLE_PATH="\${WEBKIT_INJECTED_BUNDLE_PATH:-\${DIR}/lib}"
if [ -d "\${DIR}/share/icu" ]; then
    export ICU_DATA="\${DIR}/share/icu"
fi
if [ -x "\${LOADER}" ] && [ "\${ZAWRA_USE_HOST_LOADER:-0}" != "1" ]; then
    LIB_PATH="\${DIR}/lib:\${DIR}/lib/glibc\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
    exec "\${LOADER}" --library-path "\${LIB_PATH}" "\${SCRIPT_DIR}/.${name}.bin" "\$@"
else
    export LD_LIBRARY_PATH="\${DIR}/lib\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
    exec "\${SCRIPT_DIR}/.${name}.bin" "\$@"
fi
EOF
    chmod 0755 "${BIN_DIR}/${name}"
}

# ------------------------------------------------------------------------------
# 4. Stage binaries and resources into bin/
# ------------------------------------------------------------------------------
echo "==> Staging binaries and resources..."
cp -fL "${ZAWRA_BIN}" "${BIN_DIR}/zawra"
chmod 0755 "${BIN_DIR}/zawra"
LDD_QUEUE+=("$(readlink -f "${ZAWRA_BIN}")")

# Stage optional Zig UI binaries (libzawra-ui.a is statically linked into bin/zawra)
if [[ -d "${ROOT_DIR}/ui/zig-out/bin" ]]; then
    for ui_bin in "${ROOT_DIR}/ui/zig-out/bin/"*; do
        [[ -f "${ui_bin}" && -x "${ui_bin}" ]] || continue
        cp -fL "${ui_bin}" "${BIN_DIR}/$(basename "${ui_bin}")"
        chmod 0755 "${BIN_DIR}/$(basename "${ui_bin}")"
        LDD_QUEUE+=("$(readlink -f "${ui_bin}")")
    done
fi

# Stage WebKit helper processes (WPENetworkProcess and WPEWebProcess are required)
for helper in WPENetworkProcess WPEWebProcess WPEGPUProcess; do
    if [[ -x "${WEBKIT_DIR}/bin/${helper}" ]]; then
        install_helper_binary "${WEBKIT_DIR}/bin/${helper}"
        echo "    + bin/${helper}"
    elif [[ "${helper}" == "WPENetworkProcess" || "${helper}" == "WPEWebProcess" ]]; then
        echo "Error: required WebKit helper ${helper} is missing or non-executable in ${WEBKIT_DIR}/bin." >&2
        exit 1
    else
        echo "    - bin/${helper} (optional, not present in ${WEBKIT_DIR}/bin, skipping)"
    fi
done

# Stage resources/ into bin/resources/
if [[ -d "${ROOT_DIR}/resources" ]]; then
    mkdir -p "${BIN_DIR}/resources"
    cp -a "${ROOT_DIR}/resources/." "${BIN_DIR}/resources/"
fi
if [[ -d "${WEBKIT_DIR}/bin/resources" ]]; then
    mkdir -p "${BIN_DIR}/resources"
    cp -a "${WEBKIT_DIR}/bin/resources/." "${BIN_DIR}/resources/"
elif [[ -d "${WEBKIT_DIR}/resources" ]]; then
    mkdir -p "${BIN_DIR}/resources"
    cp -a "${WEBKIT_DIR}/resources/." "${BIN_DIR}/resources/"
fi

# ------------------------------------------------------------------------------
# 5. Stage WebKit and Zawra shared libraries into lib/
# ------------------------------------------------------------------------------
echo "==> Staging WebKit and project shared libraries..."

# WebKit WPE core libraries & injected bundle
shopt -s nullglob
for lib_pattern in \
    "${WEBKIT_DIR}/lib/libWPEWebKit-2.0.so"* \
    "${WEBKIT_DIR}/lib/libWPEInjectedBundle.so"* \
    "${WEBKIT_DIR}/lib/wpe-webkit-2.0/injected-bundle/libWPEInjectedBundle.so"* \
    "${WEBKIT_DIR}/lib/libWPEPlatform-2.0.so"* \
    "${WEBKIT_DIR}/lib/libWPEPlatformHeadless-2.0.so"* \
    "${WEBKIT_DIR}/lib/libwpe-"*.so* \
    "${WEBKIT_DIR}/lib/libJavaScriptCore"*.so* \
    "${WEBKIT_DIR}/lib/libWTF"*.so* \
    "${WEBKIT_DIR}/lib/libglib-2.0.so.0"* \
    "${WEBKIT_DIR}/lib/libgobject-2.0.so.0"* \
    "${WEBKIT_DIR}/lib/libgio-2.0.so.0"*
do
    [[ -e "${lib_pattern}" ]] || continue
    copy_lib_entry "${lib_pattern}"
done

# Project-built shared libraries (hajr_ffi, zgraphics, browserdb)
for proj_lib_dir in \
    "${ROOT_DIR}/target/release" \
    "${ROOT_DIR}/target/debug" \
    "${ROOT_DIR}/dependencies/hajr/zig-out/lib" \
    "${ROOT_DIR}/dependencies/z-graphics/zig-out/lib" \
    "${ROOT_DIR}/ui/zig-out/lib" \
    "${WEBKIT_DIR}/lib"
do
    [[ -d "${proj_lib_dir}" ]] || continue
    for lib_file in \
        "${proj_lib_dir}/libbrowserdb.so"* \
        "${proj_lib_dir}/libhajr_ffi.so"* \
        "${proj_lib_dir}/libzgraphics.so"* \
        "${proj_lib_dir}/libz-graphics.so"*
    do
        [[ -e "${lib_file}" ]] || continue
        copy_lib_entry "${lib_file}"
    done
done
shopt -u nullglob

# Ensure canonical unversioned libWPEWebKit-2.0.so symlink exists for direct ZawraPageAPI linking
if [[ ! -e "${LIB_DIR}/libWPEWebKit-2.0.so" ]]; then
    first_wpe="$(find "${LIB_DIR}" -maxdepth 1 -name 'libWPEWebKit-2.0.so.*' | sort | head -n 1 || true)"
    if [[ -n "${first_wpe}" ]]; then
        ln -sfn "$(basename "${first_wpe}")" "${LIB_DIR}/libWPEWebKit-2.0.so"
    fi
fi

# ------------------------------------------------------------------------------
# 5b. Stage ICU data files
# ------------------------------------------------------------------------------
# libicudata.so is a ~14 KB stub on hosts that use external data archives;
# without a reachable icudt*.dat, JSC VM creation aborts (intlAvailableTimeZoneEntries)
# on hosts without system ICU data. Bundle every host dat archive found.
ICU_DIR="${STAGE_DIR}/share/icu"
mkdir -p "${ICU_DIR}"
icu_data_found=0
for dat in /usr/share/icu/*/icudt*l.dat; do
    [[ -f "${dat}" ]] || continue
    cp -f "${dat}" "${ICU_DIR}/"
    echo "    + share/icu/$(basename "${dat}")"
    icu_data_found=1
done
if [[ "${icu_data_found}" -ne 1 ]]; then
    echo "Warning: no ICU data files found in /usr/share/icu/*/icudt*l.dat; bundled ICU may fail on hosts without system ICU data" >&2
fi

# ------------------------------------------------------------------------------
# 5c. Stage WebKit inspector resources
# ------------------------------------------------------------------------------
# registerInspectorResourceIfNeeded() loads inspector.gresource from the
# compiled-in PKGDATADIR (/usr/local/share/wpe-webkit-2.0) unless
# WEBKIT_INSPECTOR_RESOURCES_PATH points at a directory containing it;
# without it, enabling WEBKIT_INSPECTOR_HTTP_SERVER aborts the UIProcess.
INSPECTOR_DIR="${STAGE_DIR}/share/wpe-webkit-2.0"
mkdir -p "${INSPECTOR_DIR}"
if [[ -f "${WEBKIT_DIR}/share/inspector.gresource" ]]; then
    cp -f "${WEBKIT_DIR}/share/inspector.gresource" "${INSPECTOR_DIR}/"
    echo "    + share/wpe-webkit-2.0/inspector.gresource"
else
    echo "Warning: inspector.gresource not found under ${WEBKIT_DIR}/share; remote inspector will be unavailable in bundle" >&2
fi

# ------------------------------------------------------------------------------
# 5d. Stage GStreamer plugins
# ------------------------------------------------------------------------------
# The bundle previously shipped GStreamer core libs via ldd but no plugins,
# so HTML5 <audio>/<video> had no demuxers/decoders on plugin-less hosts.
# Stage host plugins (except libsoup-dependent ones) into lib/gstreamer-1.0;
# their library closure is collected in 6b below (tolerant: missing deps of
# exotic plugins warn instead of failing packaging).
GST_PLUGIN_DIR="${LIB_DIR}/gstreamer-1.0"
mkdir -p "${GST_PLUGIN_DIR}"
gst_plugin_count=0
for gst_dir in /usr/lib/gstreamer-1.0 /usr/lib/x86_64-linux-gnu/gstreamer-1.0 /usr/libexec/gstreamer-1.0; do
    [[ -d "${gst_dir}" ]] || continue
    for plugin in "${gst_dir}"/*.so; do
        [[ -e "${plugin}" ]] || continue
        case "$(basename "${plugin}")" in
            *soup*) continue ;;  # libsoup-based (souphttpsrc): keep soup out of bundle
        esac
        cp -f "${plugin}" "${GST_PLUGIN_DIR}/"
        gst_plugin_count=$((gst_plugin_count + 1))
    done
    if [[ ${gst_plugin_count} -gt 0 ]]; then
        break
    fi
done
echo "    + lib/gstreamer-1.0/ (${gst_plugin_count} plugins)"
if [[ ${gst_plugin_count} -eq 0 ]]; then
    echo "Warning: no GStreamer plugins found on host; media playback will be unavailable in bundle" >&2
fi

# ------------------------------------------------------------------------------
# 6. Collect all shared library dependencies via ldd (including glibc & loader)
# ------------------------------------------------------------------------------
echo "==> Resolving shared library dependencies via ldd..."

RESOLVE_LD_PATH="${WEBKIT_DIR}/lib"
for extra_dir in \
    "${ROOT_DIR}/target/release" \
    "${ROOT_DIR}/target/debug" \
    "${ROOT_DIR}/dependencies/hajr/zig-out/lib" \
    "${ROOT_DIR}/dependencies/z-graphics/zig-out/lib" \
    "${ROOT_DIR}/ui/zig-out/lib"
do
    if [[ -d "${extra_dir}" ]]; then
        RESOLVE_LD_PATH="${RESOLVE_LD_PATH}:${extra_dir}"
    fi
done
if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
    RESOLVE_LD_PATH="${RESOLVE_LD_PATH}:${LD_LIBRARY_PATH}"
fi

trim_whitespace() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

strip_ldd_addr() {
    local s
    s="$(trim_whitespace "$1")"
    if [[ "${s}" =~ ^(.*)[[:space:]]+\(0x[0-9a-fA-F]+\)$ ]]; then
        s="$(trim_whitespace "${BASH_REMATCH[1]}")"
    fi
    printf '%s' "${s}"
}

collect_ldd_deps() {
    local target="$1"
    local line soname rhs resolved_path

    # Ignore non-ELF files
    if ! LC_ALL=C head -c 4 "${target}" 2>/dev/null | grep -aq $'\x7fELF'; then
        return 0
    fi

    while IFS= read -r line; do
        # Skip kernel vDSO
        case "${line}" in
            *linux-vdso.so*|*linux-gate.so*)
                continue
                ;;
        esac

        if [[ "${line}" == *" => not found"* ]]; then
            soname="$(trim_whitespace "${line%% => not found*}")"
            echo "Error: unresolved shared library '${soname}' for $(basename "${target}")" >&2
            LDD_MISSING_COUNT=$((LDD_MISSING_COUNT + 1))
            continue
        fi

        if [[ "${line}" == *" => "* ]]; then
            soname="$(trim_whitespace "${line%% => *}")"
            rhs="${line#* => }"
            resolved_path="$(strip_ldd_addr "${rhs}")"
            if [[ -n "${resolved_path}" && -e "${resolved_path}" ]]; then
                copy_lib_entry "${resolved_path}" "$(basename "${soname}")"
            fi
        else
            # Handles dynamic loader entries such as: /lib64/ld-linux-x86-64.so.2 (0x...)
            resolved_path="$(strip_ldd_addr "${line}")"
            if [[ "${resolved_path}" == /* && -e "${resolved_path}" ]]; then
                copy_lib_entry "${resolved_path}" "$(basename "${resolved_path}")"
            fi
        fi
    done < <(LD_LIBRARY_PATH="${RESOLVE_LD_PATH}" ldd "${target}" 2>/dev/null || true)
}

LDD_QUEUE_IDX=0
LDD_MISSING_COUNT=0
drain_ldd_queue() {
    local target
    while [[ ${LDD_QUEUE_IDX} -lt ${#LDD_QUEUE[@]} ]]; do
        target="${LDD_QUEUE[${LDD_QUEUE_IDX}]}"
        LDD_QUEUE_IDX=$((LDD_QUEUE_IDX + 1))
        if [[ -n "${SCANNED_ELFS["${target}"]+x}" ]]; then
            continue
        fi
        SCANNED_ELFS["${target}"]=1
        collect_ldd_deps "${target}"
    done
}

# Breadth-first traversal over original host ELF paths (safe even if /tmp is noexec)
drain_ldd_queue

# Ensure dynamic loader ld-linux-x86-64.so.2 is staged and executable
if [[ ! -e "${GLIBC_DIR}/ld-linux-x86-64.so.2" ]]; then
    for loader_candidate in \
        /lib64/ld-linux-x86-64.so.2 \
        /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 \
        /usr/lib64/ld-linux-x86-64.so.2 \
        /usr/lib/ld-linux-x86-64.so.2
    do
        if [[ -e "${loader_candidate}" ]]; then
            copy_lib_entry "${loader_candidate}" "ld-linux-x86-64.so.2"
            break
        fi
    done
fi

if [[ -e "${GLIBC_DIR}/ld-linux-x86-64.so.2" ]]; then
    chmod 0755 "$(readlink -f "${GLIBC_DIR}/ld-linux-x86-64.so.2")"
    # Expose ld-linux-x86-64.so.2 at lib/ld-linux-x86-64.so.2 while keeping libc.so.6
    # isolated in lib/glibc/ so ZAWRA_USE_HOST_LOADER=1 remains safe.
    ln -sfn "glibc/ld-linux-x86-64.so.2" "${LIB_DIR}/ld-linux-x86-64.so.2"
else
    echo "Error: failed to locate host dynamic loader ld-linux-x86-64.so.2" >&2
    exit 1
fi

if [[ ! -e "${GLIBC_DIR}/libc.so.6" ]]; then
    echo "Error: failed to bundle libc.so.6 from host runtime dependencies" >&2
    exit 1
fi

# Bundle NSS helper libraries if present alongside host libc (for glibc DNS/hosts dlopen)
for nss_dir in /lib/x86_64-linux-gnu /usr/lib/x86_64-linux-gnu /lib64 /usr/lib64 /usr/lib; do
    [[ -d "${nss_dir}" ]] || continue
    for nss_lib in libnss_files.so.2 libnss_dns.so.2 libresolv.so.2; do
        if [[ -e "${nss_dir}/${nss_lib}" && ! -e "${GLIBC_DIR}/${nss_lib}" ]]; then
            copy_lib_entry "${nss_dir}/${nss_lib}" "${nss_lib}"
        fi
    done
done

# Resolve transitive dependencies of the fallback loader and dlopen'd NSS libraries
drain_ldd_queue

if [[ ${LDD_MISSING_COUNT} -gt 0 ]]; then
    echo "Error: ${LDD_MISSING_COUNT} unresolved shared library dependency(ies) encountered during ldd traversal." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# 6b. Collect GStreamer plugin dependencies (tolerant)
# ------------------------------------------------------------------------------
# Plugins are dlopen'd by the registry at runtime, so ldd them explicitly.
# Unlike the main traversal, a missing dep of an exotic plugin must not
# fail packaging (that plugin simply won't load; core plugins resolve).
if [[ -d "${GST_PLUGIN_DIR}" ]]; then
    PLUGIN_MISSING_BEFORE=${LDD_MISSING_COUNT}
    for plugin in "${GST_PLUGIN_DIR}"/*.so; do
        [[ -e "${plugin}" ]] || continue
        collect_ldd_deps "$(readlink -f "${plugin}")"
    done
    drain_ldd_queue
    if [[ ${LDD_MISSING_COUNT} -gt ${PLUGIN_MISSING_BEFORE} ]]; then
        echo "Warning: $((LDD_MISSING_COUNT - PLUGIN_MISSING_BEFORE)) unresolved plugin dependenc(ies); affected plugins will not load" >&2
        LDD_MISSING_COUNT=${PLUGIN_MISSING_BEFORE}
    fi
fi

# Verify libhajr_ffi.so is staged if bin/zawra has DT_NEEDED for it
zawra_needs_hajr=0
if command -v readelf >/dev/null 2>&1; then
    if readelf -d "${BIN_DIR}/zawra" 2>/dev/null | grep -qE '\(NEEDED\).*\[libhajr_ffi\.so(\.[0-9]+)*\]'; then
        zawra_needs_hajr=1
    fi
elif LD_LIBRARY_PATH="${RESOLVE_LD_PATH}" ldd "${BIN_DIR}/zawra" 2>/dev/null | grep -q 'libhajr_ffi\.so'; then
    zawra_needs_hajr=1
fi
if [[ ${zawra_needs_hajr} -eq 1 && ! -e "${LIB_DIR}/libhajr_ffi.so" ]]; then
    echo "Error: bin/zawra requires libhajr_ffi.so (DT_NEEDED), but ${LIB_DIR}/libhajr_ffi.so is missing." >&2
    exit 1
fi

# Verify libWPEInjectedBundle.so is staged into lib/ for WPEWebProcess
if [[ ! -e "${LIB_DIR}/libWPEInjectedBundle.so" ]]; then
    echo "Error: libWPEInjectedBundle.so is missing from ${LIB_DIR} (expected in ${WEBKIT_DIR}/lib/libWPEInjectedBundle.so)." >&2
    exit 1
fi

# Verify libbrowserdb.so is staged if libWPEWebKit-2.0.so or bin/zawra has DT_NEEDED for it
needs_browserdb=0
for check_elf in "${BIN_DIR}/zawra" "${LIB_DIR}/libWPEWebKit-2.0.so"; do
    [[ -e "${check_elf}" ]] || continue
    if command -v readelf >/dev/null 2>&1; then
        if readelf -d "${check_elf}" 2>/dev/null | grep -qE '\(NEEDED\).*\[libbrowserdb\.so(\.[0-9]+)*\]'; then
            needs_browserdb=1
            break
        fi
    elif LD_LIBRARY_PATH="${RESOLVE_LD_PATH}" ldd "${check_elf}" 2>/dev/null | grep -q 'libbrowserdb\.so'; then
        needs_browserdb=1
        break
    fi
done
if [[ ${needs_browserdb} -eq 1 && ! -e "${LIB_DIR}/libbrowserdb.so" ]]; then
    echo "Error: libbrowserdb.so is required (DT_NEEDED), but ${LIB_DIR}/libbrowserdb.so is missing." >&2
    exit 1
fi

# Patch RUNPATH on bundled binaries and shared libraries so packaged releases
# resolve $ORIGIN libs (including transitive deps like libffi.so.7 pulled in by
# libgobject-2.0.so*, libwayland-client.so*, and libWPEWebKit-2.0.so*) cleanly
# without LD_LIBRARY_PATH or leaked build-host RPATH entries.
patch_elf_runpath() {
    local target="$1"
    local new_rpath="$2"
    LC_ALL=C head -c 4 "${target}" 2>/dev/null | grep -aq $'\x7fELF' || return 0
    patchelf --remove-rpath "${target}"
    patchelf --set-rpath "${new_rpath}" "${target}"
}

if command -v patchelf >/dev/null 2>&1; then
    echo "==> Patching RUNPATH on bundled ELF binaries and shared libraries..."
    shopt -s nullglob dotglob
    for bin_entry in "${BIN_DIR}"/* "${BIN_DIR}"/.*.bin; do
        [[ -f "${bin_entry}" && ! -L "${bin_entry}" ]] || continue
        patch_elf_runpath "${bin_entry}" '$ORIGIN/../lib'
    done
    shopt -u dotglob
    for bundled_lib in "${LIB_DIR}"/*.so*; do
        [[ -f "${bundled_lib}" && ! -L "${bundled_lib}" ]] || continue
        patch_elf_runpath "${bundled_lib}" '$ORIGIN'
    done
    # GStreamer plugins live one level deeper (lib/gstreamer-1.0) and dlopen
    # against lib/ at runtime; without an RPATH they only resolve through
    # LD_LIBRARY_PATH. Point them at the sibling lib dir.
    if [[ -d "${GST_PLUGIN_DIR}" ]]; then
        for gst_plugin in "${GST_PLUGIN_DIR}"/*.so; do
            [[ -f "${gst_plugin}" && ! -L "${gst_plugin}" ]] || continue
            patch_elf_runpath "${gst_plugin}" '$ORIGIN/..'
        done
    fi
    shopt -u nullglob

    # Verify no leaked build-host RPATH/RUNPATH remains on any patched ELF.
    if command -v readelf >/dev/null 2>&1; then
        leaked_rpath_count=0
        shopt -s nullglob dotglob
        for check_elf in "${BIN_DIR}"/* "${BIN_DIR}"/.*.bin "${LIB_DIR}"/*.so* "${GST_PLUGIN_DIR}"/*.so; do
            [[ -f "${check_elf}" && ! -L "${check_elf}" ]] || continue
            LC_ALL=C head -c 4 "${check_elf}" 2>/dev/null | grep -aq $'\x7fELF' || continue
            rpath_lines="$(readelf -d "${check_elf}" 2>/dev/null | grep -E '\((RPATH|RUNPATH)\)' || true)"
            if [[ -n "${rpath_lines}" ]] && grep -qE '/home/|'"${ROOT_DIR}"'|'"${WEBKIT_DIR}" <<<"${rpath_lines}"; then
                echo "Error: leaked build-host RPATH/RUNPATH in ${check_elf}: ${rpath_lines}" >&2
                leaked_rpath_count=$((leaked_rpath_count + 1))
            fi
        done
        shopt -u nullglob dotglob
        if [[ ${leaked_rpath_count} -gt 0 ]]; then
            echo "Error: ${leaked_rpath_count} bundled ELF(s) still contain leaked build-host RPATH/RUNPATH entries." >&2
            exit 1
        fi
    fi
else
    echo "Warning: patchelf not found; bundled ELFs may retain build-host RPATH and fail to resolve transitive libs (e.g. libffi.so.7) without LD_LIBRARY_PATH." >&2
fi

# ------------------------------------------------------------------------------
# 7. Generate portable launcher wrapper (run-zawra.sh)
# ------------------------------------------------------------------------------
echo "==> Generating run-zawra.sh launcher..."
cat > "${STAGE_DIR}/run-zawra.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export ZAWRA_WEBKIT_BUILD_DIR="${BUNDLE_DIR}"
export WPE_PATH="${BUNDLE_DIR}/lib"
export ZAWRA_WPE_LIB_PATH="${BUNDLE_DIR}/lib/libWPEWebKit-2.0.so"
export WEBKIT_EXEC_PATH="${BUNDLE_DIR}/bin"
export WEBKIT_INJECTED_BUNDLE_PATH="${BUNDLE_DIR}/lib"
if [[ -d "${BUNDLE_DIR}/share/icu" ]]; then
    export ICU_DATA="${BUNDLE_DIR}/share/icu"
fi
if [[ -d "${BUNDLE_DIR}/bin/resources/pdfium" ]]; then
    export ZAWRA_PDFIUM_DIR="${ZAWRA_PDFIUM_DIR:-${BUNDLE_DIR}/bin/resources/pdfium}"
fi
if [[ -f "${BUNDLE_DIR}/share/wpe-webkit-2.0/inspector.gresource" ]]; then
    export WEBKIT_INSPECTOR_RESOURCES_PATH="${WEBKIT_INSPECTOR_RESOURCES_PATH:-${BUNDLE_DIR}/share/wpe-webkit-2.0}"
fi
if [[ -d "${BUNDLE_DIR}/lib/gstreamer-1.0" ]]; then
    # Override the *system* plugin path so only bundled plugins are scanned;
    # GST_PLUGIN_PATH_1_0 would add the bundle on top of host plugin dirs and
    # let host plugins load against the bundled libs.
    export GST_PLUGIN_SYSTEM_PATH_1_0="${BUNDLE_DIR}/lib/gstreamer-1.0"
fi
export WEBKIT_DISABLE_DMABUF_RENDERER="${WEBKIT_DISABLE_DMABUF_RENDERER:-1}"
export WEBKIT_SKIA_ENABLE_CPU_RENDERING="${WEBKIT_SKIA_ENABLE_CPU_RENDERING:-0}"
# Preserve host VA-API driver overrides (vendor-neutral; never hardcode iHD/radeonsi)
# and enable generic /dev/dri/renderD* detection when a DRM render node exists.
if [[ -n "${LIBVA_DRIVERS_PATH:-}" ]]; then
    export LIBVA_DRIVERS_PATH
fi
if [[ -n "${LIBVA_DRIVER_NAME:-}" ]]; then
    export LIBVA_DRIVER_NAME
fi
for _dri_node in /dev/dri/renderD*; do
    if [[ -e "${_dri_node}" ]]; then
        export ZAWRA_DRM_RENDER_NODE="${ZAWRA_DRM_RENDER_NODE:-${_dri_node}}"
        export GST_VA_ALL_DRIVERS="${GST_VA_ALL_DRIVERS:-1}"
        export GST_VAAPI_ALL_DRIVERS="${GST_VAAPI_ALL_DRIVERS:-1}"
        break
    fi
done
unset _dri_node

# Unify BrowserDB profile path across UIProcess/auxiliary processes (absolute only)
# Honor legacy ZAWRA_PROFILE when ZAWRA_PROFILE_DIR is unset (direct bin/zawra does).
if [[ -z "${ZAWRA_PROFILE_DIR:-}" && -n "${ZAWRA_PROFILE:-}" ]]; then
    export ZAWRA_PROFILE_DIR="${ZAWRA_PROFILE}"
fi
if [[ -z "${ZAWRA_PROFILE_DIR:-}" && -n "${HOME:-}" ]]; then
    export ZAWRA_PROFILE_DIR="${HOME}/.zawra/profile"
fi
if [[ -n "${ZAWRA_PROFILE_DIR:-}" && "${ZAWRA_PROFILE_DIR}" != /* ]]; then
    ZAWRA_PROFILE_DIR="${PWD}/${ZAWRA_PROFILE_DIR}"
    export ZAWRA_PROFILE_DIR
fi
if [[ -n "${ZAWRA_PROFILE_DIR:-}" ]]; then
    export ZAWRA_PROFILE="${ZAWRA_PROFILE_DIR}"
fi
# Redirect GStreamer media temp files (WebKit-Media-XXXXXX) away from host /var/tmp.
export TMPDIR="${TMPDIR:-/tmp}"
if [[ -z "${XDG_CACHE_HOME:-}" && -n "${ZAWRA_PROFILE_DIR:-}" ]]; then
    export XDG_CACHE_HOME="${ZAWRA_PROFILE_DIR}/cache"
fi

LOADER="${BUNDLE_DIR}/lib/ld-linux-x86-64.so.2"
if [[ ! -x "${LOADER}" ]]; then
    LOADER="${BUNDLE_DIR}/lib/glibc/ld-linux-x86-64.so.2"
fi

if [[ -x "${LOADER}" && "${ZAWRA_USE_HOST_LOADER:-0}" != "1" ]]; then
    LIB_PATH="${BUNDLE_DIR}/lib:${BUNDLE_DIR}/lib/glibc${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    exec "${LOADER}" --library-path "${LIB_PATH}" "${BUNDLE_DIR}/bin/zawra" "$@"
else
    export LD_LIBRARY_PATH="${BUNDLE_DIR}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    exec "${BUNDLE_DIR}/bin/zawra" "$@"
fi
EOF
chmod 0755 "${STAGE_DIR}/run-zawra.sh"

# ------------------------------------------------------------------------------
# 8. Pack tarball and print summary
# ------------------------------------------------------------------------------
echo "==> Packing ${OUT_TARBALL}..."
mkdir -p "$(dirname "${OUT_TARBALL}")"
tar -C "${TMP_ROOT}" -czf "${OUT_TARBALL}" "${BUNDLE_NAME}"

TARBALL_SIZE="$(du -h "${OUT_TARBALL}" | awk '{print $1}')"
UNPACKED_SIZE="$(du -sh "${STAGE_DIR}" | awk '{print $1}')"
LIB_COUNT="$(find "${LIB_DIR}" -maxdepth 2 \( -type f -o -type l \) | wc -l | awk '{print $1}')"
OUT_BASENAME="$(basename "${OUT_TARBALL}")"

echo ""
echo "=== Release bundle created ==="
echo "  Tarball:        ${OUT_TARBALL}"
echo "  Compressed:     ${TARBALL_SIZE}"
echo "  Unpacked:       ${UNPACKED_SIZE}"
echo "  Bundled libs:   ${LIB_COUNT}"
echo ""
echo "Quick test:"
echo "  tar -xzf ${OUT_BASENAME} && ./${BUNDLE_NAME}/run-zawra.sh --headless https://example.com"
echo ""
echo "Quick GitHub release upload:"
echo "  gh release create v0.1.0 \"${OUT_TARBALL}\" --title \"Zawra Browser Linux x86_64\" --notes \"Portable Linux x86_64 release bundle (glibc + WPE WebKit self-contained).\""
