#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${GESTURE_VENV:-$APP_DIR/.venv}"
RUN_AFTER_INSTALL=false
INSTALL_SYSTEM=true
TRY_NPU=true

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

while (( $# )); do
    case "$1" in
        --run) RUN_AFTER_INSTALL=true ;;
        --skip-system-deps) INSTALL_SYSTEM=false ;;
        --cpu) TRY_NPU=false ;;
        -h|--help)
            cat <<'HELP'
Usage: ./install.sh [--run] [--cpu] [--skip-system-deps]
  --run               Open the demo after verification (desktop session required).
  --cpu               Use MediaPipe CPU even on RK3576.
  --skip-system-deps  Use native libraries and FFmpeg already on the device.

The project uses CPython 3.10–3.12. Set GESTURE_PYTHON to select a
compatible interpreter, or GESTURE_VENV to use an absolute path on another disk.
After installation, run python3 main.py from src in the device desktop.
HELP
            exit 0 ;;
        *) fail "Unknown option: $1 (see ./install.sh --help)." ;;
    esac
    shift
done

[[ "$VENV_DIR" = /* ]] || fail 'GESTURE_VENV must be an absolute path.'
(( EUID != 0 )) || fail 'Run ./install.sh as the desktop user. The script uses sudo for APT when needed.'
unset PYTHONHOME PYTHONPATH

case "$(uname -sm)" in
    'Linux aarch64'|'Linux x86_64') ;;
    *) fail 'This release needs a 64-bit ARM or x86 Linux firmware.' ;;
esac
glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
if [[ ! "$glibc" =~ ^glibc\ ([0-9]+)\.([0-9]+) ]] ||
   (( BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 31) )); then
    fail 'The prebuilt Qt/Python dependencies require glibc 2.31 or newer. Use a compatible firmware.'
fi

venv_python="$VENV_DIR/bin/python"
usable_python() {
    "$1" -I -c 'import ensurepip, ssl, sys; sys.exit(not (sys.implementation.name == "cpython" and (3, 10) <= sys.version_info[:2] <= (3, 12)))' >/dev/null 2>&1
}

find_python() {
    local candidate
    for candidate in python3 python3.11 python3.10 python3.12 \
        "${PYENV_ROOT:-$HOME/.pyenv}"/versions/*/bin/python3; do
        if command -v "$candidate" >/dev/null && usable_python "$candidate"; then
            command -v "$candidate"
            return
        fi
    done
    return 1
}

package_installed() {
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" == installed ]]
}

install_system_packages() {
    local group package candidate selected
    local -a missing=() install=()
    local -a groups=(ca-certificates ffmpeg pulseaudio-utils libportaudio2
        libgl1 libegl1 libdbus-1-3 libfontconfig1 libglib2.0-0t64/libglib2.0-0
        libx11-xcb1 libxkbcommon-x11-0 libxcb-cursor0 libxcb-icccm4
        libxcb-image0 libxcb-keysyms1 libxcb-randr0 libxcb-render-util0
        libxcb-shape0 libxcb-xinerama0 libxcb-xkb1
        libwayland-client0 libwayland-cursor0 libwayland-egl1)
    local -a alternatives

    if [[ ! -x "$venv_python" && -z "${GESTURE_PYTHON:-}" ]] && ! find_python >/dev/null; then
        groups+=(python3-venv)
    fi
    for group in "${groups[@]}"; do
        IFS=/ read -ra alternatives <<< "$group"
        selected=
        for package in "${alternatives[@]}"; do
            if package_installed "$package"; then
                selected="$package"
                break
            fi
        done
        [[ -n "$selected" ]] || missing+=("$group")
    done
    (( ${#missing[@]} )) || return 0

    command -v sudo >/dev/null || fail 'Install the native packages as an administrator, then use --skip-system-deps.'
    printf 'Installing native packages for this firmware: %s\n' "${missing[*]}"
    sudo apt-get -o APT::Update::Error-Mode=any update ||
        fail 'APT could not refresh its configured repositories. Check network access and firmware sources.'
    for group in "${missing[@]}"; do
        IFS=/ read -ra alternatives <<< "$group"
        selected=
        for package in "${alternatives[@]}"; do
            candidate="$(LC_ALL=C apt-cache policy "$package" | awk '/Candidate:/ {print $2}')"
            if [[ -n "$candidate" && "$candidate" != '(none)' ]]; then
                selected="$package"
                break
            fi
        done
        [[ -n "$selected" ]] || fail "No APT package for $group. Check your firmware repositories or provision its native dependencies and use --skip-system-deps."
        install+=("$selected")
    done
    sudo apt-get install -y --no-install-recommends "${install[@]}" ||
        fail 'APT could not install the native packages.'
}

prepare_python() {
    local bootstrap="$APP_DIR/.gesture-runtime/bootstrap" uv_bin
    if [[ -n "${GESTURE_PYTHON:-}" ]]; then
        python_bin="$(command -v "$GESTURE_PYTHON")" &&
            usable_python "$python_bin" ||
            fail 'GESTURE_PYTHON must point to CPython 3.10–3.12 with venv and SSL support.'
    elif python_bin="$(find_python)"; then
        return
    else
        printf 'Downloading a project-local Python 3.11 with uv.\n'
        if ! uv_bin="$(command -v uv)"; then
            command -v python3 >/dev/null ||
                fail 'Provide CPython 3.10–3.12 via GESTURE_PYTHON or install uv.'
            if [[ ! -x "$bootstrap/bin/uv" ]]; then
                python3 -m venv "$bootstrap" ||
                    fail 'Install python3-venv or provide a compatible GESTURE_PYTHON.'
                "$bootstrap/bin/python" -m pip install --disable-pip-version-check \
                    --timeout "${PIP_TIMEOUT:-60}" --only-binary=:all: 'uv>=0.10,<1' ||
                    fail 'Could not install uv. Check the Python package index or set GESTURE_PYTHON.'
            fi
            uv_bin="$bootstrap/bin/uv"
        fi
        export UV_PYTHON_INSTALL_DIR="$APP_DIR/.gesture-runtime/python"
        "$uv_bin" python install --no-bin 3.11 ||
            fail 'Could not download Python 3.11. Check access to GitHub releases or set GESTURE_PYTHON.'
        python_bin="$("$uv_bin" python find --managed-python 3.11)"
    fi
}

printf 'Preparing system dependencies.\n'
if "$INSTALL_SYSTEM"; then
    if command -v apt-get >/dev/null; then
        install_system_packages
    else
        printf 'APT is unavailable. Checking the firmware’s preinstalled runtime.\n'
    fi
fi
for binary in ffmpeg ffplay; do
    command -v "$binary" >/dev/null || fail "Install $binary using your firmware's package manager."
done

if [[ -f "$VENV_DIR/pyvenv.cfg" ]]; then
    usable_python "$venv_python" ||
        fail "The virtual environment at $VENV_DIR is no longer compatible. Use a fresh GESTURE_VENV path."
    if [[ -n "${GESTURE_PYTHON:-}" ]]; then
        prepare_python
        base_python="$("$venv_python" -I -c 'import os, sys; print(os.path.realpath(sys._base_executable))')"
        requested_python="$("$python_bin" -I -c 'import os, sys; print(os.path.realpath(sys._base_executable))')"
        [[ "$base_python" == "$requested_python" ]] ||
            fail 'The existing environment uses a different interpreter. Use a fresh GESTURE_VENV path.'
    fi
else
    [[ ! -e "$VENV_DIR" ]] || fail "$VENV_DIR exists and is not a virtual environment."
    prepare_python
    printf 'Creating the project environment with %s.\n' "$python_bin"
    "$python_bin" -m venv "$VENV_DIR"
fi

printf 'Installing Python dependencies (%s).\n' "$("$venv_python" --version)"
pip_install=("$venv_python" -m pip install --disable-pip-version-check
    --timeout "${PIP_TIMEOUT:-60}" --only-binary=:all:)
"${pip_install[@]}" 'pip>=25.2,<27' ||
    fail 'Could not prepare a pip version with resumable downloads.'
"${pip_install[@]}" -r "$APP_DIR/requirements.txt" ||
    fail 'Python dependencies could not be installed. Check the configured package index and wheel availability.'
"$venv_python" -m pip check

cd -- "$APP_DIR/src"
printf 'Checking Qt, CPU inference and sample video decoding.\n'
QT_QPA_PLATFORM=offscreen GESTURE_BACKEND=cpu "$venv_python" - <<'PY'
import av
import numpy as np
from PySide6.QtWidgets import QApplication, QWidget
from main import MediaPipeGestureRecognizer

app = QApplication([])
window = QWidget()
window.show()
app.processEvents()

with av.open("../docs/oceans.mp4") as video:
    frame = next(video.decode(video=0))
    assert frame.width > 0 and frame.height > 0

recognizer = MediaPipeGestureRecognizer()
try:
    recognizer.hands.process(np.zeros((360, 480, 3), dtype=np.uint8))
finally:
    recognizer.hands.close()
print("Qt, CPU inference and video decoding passed.")
PY

backend=cpu
if "$TRY_NPU" && "$venv_python" -c 'import sys; from npu_hands import is_rk3576; sys.exit(not is_rk3576())'; then
    printf 'Checking RK3576 NPU runtime.\n'
    if "${pip_install[@]}" -r "$APP_DIR/requirements.txt" 'rknn-toolkit-lite2==2.3.2' &&
        GESTURE_BACKEND=npu timeout 60s "$venv_python" - <<'PY'
import numpy as np
from npu_hands import create_hands

hands = create_hands()
try:
    blank = np.zeros((360, 480, 3), dtype=np.uint8)
    hands.process(blank)
    points, confidence = hands._landmarks(blank, (240, 180, 224, 0))
    if points.shape != (21, 3) or not np.isfinite(points).all() or not np.isfinite(confidence):
        raise RuntimeError("Invalid NPU landmark output")
finally:
    hands.close()
print("RK3576 NPU verification passed.")
PY
    then
        backend=auto
    else
        printf 'RKNN is unavailable on this firmware. The verified CPU backend will be used.\n' >&2
    fi
fi
"$venv_python" -m pip check
printf '%s\n' "$backend" > "$VENV_DIR/gesture-backend"

printf 'Deployment complete. Start from the device desktop with:\n  cd %q && python3 main.py\n' "$APP_DIR/src"
if "$RUN_AFTER_INSTALL"; then
    exec "$APP_DIR/run"
fi
