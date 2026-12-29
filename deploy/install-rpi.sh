#!/usr/bin/env bash
set -Eeuo pipefail

INSTALL_DIR="/opt/vectornav"
VENV_DIR="${INSTALL_DIR}/venv"
LOG_DIR="/var/lib/vectornav/logs"
SERVICE_USER="vectornav"
SERVICE_NAME="vectornav-logger.service"
DASHBOARD_SERVICE_NAME="vectornav-dashboard.service"
CONFIG_FILE="/etc/default/vectornav-logger"
AUTH_FILE="/var/lib/vectornav/dashboard-auth.json"
VECTORNAV_BUILD_STAMP="${INSTALL_DIR}/.vectornav-build.sha256"
VECTORNAV_WHEEL=""
PORT="/dev/ttyUSB0"
BAUD="460800"
RATE="40"
DASHBOARD_PORT="8080"
PWM_PORT=""
START_SERVICE=1
FORCE_REBUILD=0

usage() {
    cat <<'EOF'
Install the RFR VN-300 logger on Raspberry Pi OS 64-bit.

Usage:
  sudo ./deploy/install-rpi.sh [options]

Options:
  --port DEVICE     Serial device (default: /dev/ttyUSB0)
  --baud RATE       Serial baud rate (default: 460800)
  --rate DIVISOR    VN-300 400 Hz rate divisor (default: 40, or 10 Hz)
  --dashboard-port  Dashboard HTTP port (default: 8080)
  --vectornav-wheel PATH
                     Install a prebuilt ARM64 wheel instead of compiling
  --rebuild         Rebuild the native VectorNav extension even if unchanged
  --pwm-port DEVICE Enable Nano coolant logging (usually /dev/serial0)
  --no-start        Install and enable the service without starting it now
  -h, --help        Show this help
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

log() {
    echo
    echo "==> $*"
}

while (($# > 0)); do
    case "$1" in
        --port)
            (($# >= 2)) || die "--port requires a value"
            PORT="$2"
            shift 2
            ;;
        --baud)
            (($# >= 2)) || die "--baud requires a value"
            BAUD="$2"
            shift 2
            ;;
        --rate)
            (($# >= 2)) || die "--rate requires a value"
            RATE="$2"
            shift 2
            ;;
        --dashboard-port)
            (($# >= 2)) || die "--dashboard-port requires a value"
            DASHBOARD_PORT="$2"
            shift 2
            ;;
        --vectornav-wheel)
            (($# >= 2)) || die "--vectornav-wheel requires a path"
            VECTORNAV_WHEEL="$2"
            shift 2
            ;;
        --pwm-port)
            (($# >= 2)) || die "--pwm-port requires a value"
            PWM_PORT="$2"
            shift 2
            ;;
        --no-start)
            START_SERVICE=0
            shift
            ;;
        --rebuild)
            FORCE_REBUILD=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

[[ ${EUID} -eq 0 ]] || die "run this installer with sudo"
[[ "$(uname -s)" == "Linux" ]] || die "this installer only supports Linux"
[[ "$(getconf LONG_BIT)" == "64" ]] ||
    die "Raspberry Pi OS 64-bit is required; install a 64-bit OS and retry"
[[ "${BAUD}" =~ ^(9600|19200|38400|57600|115200|128000|230400|460800|921600)$ ]] ||
    die "unsupported baud rate: ${BAUD}"
[[ "${RATE}" =~ ^[0-9]+$ ]] || die "--rate must be an integer"
((RATE >= 1 && RATE <= 65535)) || die "--rate must be between 1 and 65535"
[[ "${DASHBOARD_PORT}" =~ ^[0-9]+$ ]] || die "--dashboard-port must be an integer"
((DASHBOARD_PORT >= 1 && DASHBOARD_PORT <= 65535)) ||
    die "--dashboard-port must be between 1 and 65535"
[[ "${PORT}" =~ ^/dev/[A-Za-z0-9._/+:-]+$ ]] ||
    die "--port must be an absolute /dev path without whitespace"
if [[ -n "${PWM_PORT}" ]]; then
    [[ "${PWM_PORT}" =~ ^/dev/[A-Za-z0-9._/+:-]+$ ]] || die "invalid --pwm-port"
    [[ "${PWM_PORT}" != "${PORT}" ]] || die "Nano and VectorNav need separate serial ports"
fi
if [[ -n "${VECTORNAV_WHEEL}" ]]; then
    [[ -f "${VECTORNAV_WHEEL}" ]] ||
        die "VectorNav wheel not found: ${VECTORNAV_WHEEL}"
    VECTORNAV_WHEEL="$(readlink -f -- "${VECTORNAV_WHEEL}")"
    [[ "${VECTORNAV_WHEEL}" == *.whl ]] ||
        die "--vectornav-wheel must point to a .whl file"
fi

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="$(dirname -- "${SCRIPT_DIR}")"
[[ -f "${SOURCE_DIR}/rfr_vn300_logger.py" ]] ||
    die "could not find rfr_vn300_logger.py above ${SCRIPT_DIR}"
[[ -f "${SOURCE_DIR}/python/pyproject.toml" ]] ||
    die "could not find the VectorNav Python package"
[[ -f "${SOURCE_DIR}/dashboard/pyproject.toml" ]] ||
    die "dashboard submodule missing; run git submodule update --init --recursive before installing"

log "Installing Raspberry Pi OS dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update
APT_PACKAGES=(curl python3-venv)
if [[ -z "${VECTORNAV_WHEEL}" ]]; then
    APT_PACKAGES+=(build-essential python3-dev)
fi
apt-get install --yes "${APT_PACKAGES[@]}"
python3 -c 'import sys; raise SystemExit(sys.version_info < (3, 10))' ||
    die "Python 3.10+ is required; use Raspberry Pi OS Bookworm or newer"

log "Installing uv"
if [[ -x /usr/local/bin/uv ]]; then
    echo "Using existing $(/usr/local/bin/uv --version)"
elif command -v uv >/dev/null 2>&1; then
    install -m 0755 "$(command -v uv)" /usr/local/bin/uv
else
    curl -LsSf https://astral.sh/uv/install.sh |
        env UV_UNMANAGED_INSTALL=/usr/local/bin sh
fi
/usr/local/bin/uv --version

for service in "${DASHBOARD_SERVICE_NAME}" "${SERVICE_NAME}" "pwm-logger.service"; do
    if systemctl is-active --quiet "${service}" 2>/dev/null; then
        log "Stopping the existing ${service}"
        systemctl stop "${service}"
    fi
done

log "Creating the ${SERVICE_USER} service account"
if ! getent passwd "${SERVICE_USER}" >/dev/null; then
    useradd \
        --system \
        --home-dir "${INSTALL_DIR}" \
        --shell /usr/sbin/nologin \
        "${SERVICE_USER}"
fi
usermod --append --groups dialout "${SERVICE_USER}"

log "Installing repository files in ${INSTALL_DIR}"
install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${INSTALL_DIR}"
install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${LOG_DIR}"
if [[ "${SOURCE_DIR}" != "${INSTALL_DIR}" ]]; then
    cp -a "${SOURCE_DIR}/." "${INSTALL_DIR}/"
fi
chown -R "${SERVICE_USER}:${SERVICE_USER}" "${INSTALL_DIR}" /var/lib/vectornav

INSTALLED_VECTORNAV_WHEEL=""
if [[ -n "${VECTORNAV_WHEEL}" ]]; then
    install -d -o "${SERVICE_USER}" -g "${SERVICE_USER}" \
        "${INSTALL_DIR}/wheels"
    INSTALLED_VECTORNAV_WHEEL="${INSTALL_DIR}/wheels/$(basename -- "${VECTORNAV_WHEEL}")"
    if [[ "${VECTORNAV_WHEEL}" != "${INSTALLED_VECTORNAV_WHEEL}" ]]; then
        install -m 0644 -o "${SERVICE_USER}" -g "${SERVICE_USER}" \
            "${VECTORNAV_WHEEL}" "${INSTALLED_VECTORNAV_WHEEL}"
    fi
fi

log "Creating the Python environment"
if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
    runuser -u "${SERVICE_USER}" -- env \
        UV_NO_CONFIG=1 \
        /usr/local/bin/uv venv \
        --python /usr/bin/python3 \
        "${VENV_DIR}"
else
    echo "Reusing ${VENV_DIR}"
fi

log "Checking the core VectorNav extension"
if [[ -n "${INSTALLED_VECTORNAV_WHEEL}" ]]; then
    PYTHON_TAG="$(
        "${VENV_DIR}/bin/python" -c \
            'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}")'
    )"
    WHEEL_NAME="$(basename -- "${INSTALLED_VECTORNAV_WHEEL}")"
    [[ "$(uname -m)" == "aarch64" ]] ||
        die "the supplied wheel requires a 64-bit ARM Raspberry Pi OS"
    [[ "${WHEEL_NAME}" =~ -${PYTHON_TAG}-${PYTHON_TAG}-(linux_aarch64|manylinux_[A-Za-z0-9_.]*_aarch64)\.whl$ ]] ||
        die "wheel ${WHEEL_NAME} does not match ${PYTHON_TAG} on Linux ARM64"
    VECTORNAV_BUILD_HASH="wheel:$(sha256sum "${INSTALLED_VECTORNAV_WHEEL}" | awk '{print $1}')"
else
    VECTORNAV_BUILD_HASH="$(
        {
            printf '%s\n' "vectornav-core-v2" "CXXFLAGS=-O0 -g0"
            "${VENV_DIR}/bin/python" -VV
            g++ -dumpmachine
            g++ -dumpfullversion -dumpversion
            find \
                "${INSTALL_DIR}/cpp/include" \
                "${INSTALL_DIR}/cpp/libs" \
                "${INSTALL_DIR}/cpp/src" \
                "${INSTALL_DIR}/python/include" \
                "${INSTALL_DIR}/python/src" \
                -type f -print0 | sort -z | xargs -0 sha256sum
            sha256sum \
                "${INSTALL_DIR}/python/pyproject.toml" \
                "${INSTALL_DIR}/python/setup.py"
        } | sha256sum | awk '{print $1}'
    )"
fi

INSTALLED_BUILD_HASH=""
if [[ -f "${VECTORNAV_BUILD_STAMP}" ]]; then
    read -r INSTALLED_BUILD_HASH <"${VECTORNAV_BUILD_STAMP}" || true
fi

if ((FORCE_REBUILD == 0)) && \
    [[ "${INSTALLED_BUILD_HASH}" == "${VECTORNAV_BUILD_HASH}" ]] && \
    runuser -u "${SERVICE_USER}" -- \
        "${VENV_DIR}/bin/python" -c "import vectornav"; then
    echo "VectorNav native sources are unchanged; reusing the installed extension."
else
    if [[ -n "${INSTALLED_VECTORNAV_WHEEL}" ]]; then
        log "Installing the prebuilt VectorNav extension"
        runuser -u "${SERVICE_USER}" -- env \
            UV_NO_CONFIG=1 \
            /usr/local/bin/uv pip install \
            --reinstall \
            --python "${VENV_DIR}/bin/python" \
            "${INSTALLED_VECTORNAV_WHEEL}"
    else
        log "Building and installing the core VectorNav extension"
        echo "Native compilation can take several minutes on a Pi Zero 2 W."
        runuser -u "${SERVICE_USER}" -- env \
            CXXFLAGS="-O0 -g0" \
            MAX_JOBS=1 \
            UV_NO_CONFIG=1 \
            /usr/local/bin/uv --verbose pip install \
            --reinstall \
            --python "${VENV_DIR}/bin/python" \
            "${INSTALL_DIR}/python"
    fi
    printf '%s\n' "${VECTORNAV_BUILD_HASH}" >"${VECTORNAV_BUILD_STAMP}.tmp"
    chown "${SERVICE_USER}:${SERVICE_USER}" "${VECTORNAV_BUILD_STAMP}.tmp"
    chmod 0644 "${VECTORNAV_BUILD_STAMP}.tmp"
    mv -f "${VECTORNAV_BUILD_STAMP}.tmp" "${VECTORNAV_BUILD_STAMP}"
fi

log "Verifying the VectorNav extension"
runuser -u "${SERVICE_USER}" -- \
    "${VENV_DIR}/bin/python" -c \
    "from vectornav import Sensor, Registers; print('VectorNav import successful')"

log "Installing the logger and dashboard"
runuser -u "${SERVICE_USER}" -- env \
    UV_NO_CONFIG=1 \
    /usr/local/bin/uv pip install \
    --reinstall \
    --python "${VENV_DIR}/bin/python" \
    "${INSTALL_DIR}" \
    "${INSTALL_DIR}/dashboard"

GENERATED_PIN=""
if [[ ! -f "${AUTH_FILE}" ]]; then
    log "Generating the dashboard operator PIN"
    PIN_OUTPUT="$(
        runuser -u "${SERVICE_USER}" -- \
            "${VENV_DIR}/bin/python" -m vectornav_dashboard.auth \
            --create "${AUTH_FILE}"
    )"
    GENERATED_PIN="${PIN_OUTPUT#PIN=}"
fi
chown "${SERVICE_USER}:${SERVICE_USER}" "${AUTH_FILE}"
chmod 0640 "${AUTH_FILE}"

log "Installing the systemd services"
install -m 0644 \
    "${INSTALL_DIR}/deploy/vectornav-logger.service" \
    "/etc/systemd/system/${SERVICE_NAME}"
install -m 0644 \
    "${INSTALL_DIR}/deploy/vectornav-dashboard.service" \
    "/etc/systemd/system/${DASHBOARD_SERVICE_NAME}"
{
    echo "# Generated by ${INSTALL_DIR}/deploy/install-rpi.sh"
    if [[ -n "${PWM_PORT}" ]]; then
        printf 'PWM_PORT=%s\n' "${PWM_PORT}"
    fi
    printf 'VECTORNAV_PORT=%s\n' "${PORT}"
    printf 'VECTORNAV_BAUD=%s\n' "${BAUD}"
    printf 'VECTORNAV_RATE=%s\n' "${RATE}"
    printf 'VECTORNAV_OUTPUT_DIR=%s\n' "${LOG_DIR}"
    printf 'VECTORNAV_DASHBOARD_PORT=%s\n' "${DASHBOARD_PORT}"
} >"${CONFIG_FILE}"
chmod 0644 "${CONFIG_FILE}"

install -m 0644 "${INSTALL_DIR}/deploy/pwm-logger.service" /etc/systemd/system/pwm-logger.service
systemctl daemon-reload
if [[ -n "${PWM_PORT}" ]]; then
    systemctl enable pwm-logger.service
    if ((START_SERVICE)); then
        systemctl restart pwm-logger.service
    fi
else
    systemctl disable pwm-logger.service
fi
systemctl enable "${SERVICE_NAME}"
systemctl enable "${DASHBOARD_SERVICE_NAME}"

if ((START_SERVICE == 0)); then
    log "Installation complete; services enabled but not started"
    echo "Start them with:"
    echo "  sudo systemctl start ${SERVICE_NAME} ${DASHBOARD_SERVICE_NAME}"
elif [[ ! -e "${PORT}" ]]; then
    log "Installation complete; ${PORT} is not currently present"
    systemctl restart "${DASHBOARD_SERVICE_NAME}"
    echo "The dashboard is running; the logger is enabled but was not started."
    echo "Connect the sensor, verify its device path, then run:"
    echo "  sudo systemctl start ${SERVICE_NAME}"
else
    log "Starting VectorNav services"
    systemctl restart "${SERVICE_NAME}" "${DASHBOARD_SERVICE_NAME}"
    systemctl --no-pager --full status "${SERVICE_NAME}" || {
        echo
        echo "The service did not start successfully. Inspect its log with:"
        echo "  journalctl -u ${SERVICE_NAME} -n 100 --no-pager"
        exit 1
    }
    systemctl --no-pager --full status "${DASHBOARD_SERVICE_NAME}" || {
        echo "Inspect dashboard logs with:"
        echo "  journalctl -u ${DASHBOARD_SERVICE_NAME} -n 100 --no-pager"
        exit 1
    }
fi

echo
echo "Configuration: ${CONFIG_FILE}"
echo "CSV directory: ${LOG_DIR}"
echo "Dashboard:     http://$(hostname -I | awk '{print $1}'):${DASHBOARD_PORT}"
if [[ -n "${GENERATED_PIN}" ]]; then
    echo "Operator PIN:  ${GENERATED_PIN}"
    echo "Save this PIN now; only its salted hash is stored."
else
    echo "Operator PIN:  preserved from the existing installation"
fi
echo "Logger logs:   journalctl -u ${SERVICE_NAME} -f"
echo "Dashboard logs: journalctl -u ${DASHBOARD_SERVICE_NAME} -f"
