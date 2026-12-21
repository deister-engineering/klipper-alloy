#!/usr/bin/env bash
set -euo pipefail

CONFIG_TEMPLATE=""
CONFIG_TEMPLATE_TEMP=""
rendered_config=""
BUILD_DIR=""
FLUENT_BIT_CONFIG=/etc/fluent-bit/fluent-bit.conf
FLUENT_BIT_VERSION=5.2.2

if [[ -n ${BASH_SOURCE[0]:-} && -f ${BASH_SOURCE[0]} ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -r $script_dir/fluent-bit.conf ]]; then
    CONFIG_TEMPLATE="$script_dir/fluent-bit.conf"
  fi
fi

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

prompt_value() {
  local variable="$1"
  local prompt="$2"
  local default_value="$3"
  local answer

  if ! answer="$(whiptail --title "Klipper Fluent Bit installer" \
    --inputbox "$prompt" 10 70 "$default_value" 3>&1 1>&2 2>&3)"; then
    die "Input cancelled for $variable."
  fi
  [[ -n $answer ]] || die "$variable cannot be empty."
  printf -v "$variable" '%s' "$answer"
}

cleanup() {
  if [[ -n $rendered_config ]]; then
    rm -f -- "$rendered_config"
  fi
  if [[ -n $CONFIG_TEMPLATE_TEMP ]]; then
    rm -f -- "$CONFIG_TEMPLATE_TEMP"
  fi
  if [[ -n $BUILD_DIR ]]; then
    rm -rf -- "$BUILD_DIR"
  fi
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || die "Run this script as root (for example: sudo -E bash install.sh)."
command -v apt-get >/dev/null || die "This installer supports Debian-based systems with apt-get."
command -v systemctl >/dev/null || die "systemd is required to run Fluent Bit as a service."

dpkg_arch="$(dpkg --print-architecture)"
machine_arch="$(uname -m)"
case "$dpkg_arch:$machine_arch" in
  amd64:x86_64|arm64:aarch64|armhf:armv7l)
    ;;
  *)
    die "Unsupported architecture: dpkg=$dpkg_arch, kernel=$machine_arch. Supported architectures are amd64/x86_64, arm64/aarch64, and armhf/armv7l."
    ;;
esac

# Remove the repository entry managed below before apt-get update, in case an
# earlier installer run configured a suite Fluent Bit does not publish.
rm -f -- /etc/apt/sources.list.d/fluent-bit.list

apt_updated=0
if [[ -z ${KLIPPER_USER:-} || -z ${LOKI_HOST:-} || -z ${LOKI_PORT:-} ]]; then
  if ! command -v whiptail >/dev/null; then
    apt-get update
    apt_updated=1
    DEBIAN_FRONTEND=noninteractive apt-get install -y whiptail
  fi
  [[ -t 0 && -t 1 ]] || die "Missing settings require an interactive terminal, or set the environment variables."
  [[ -n ${KLIPPER_USER:-} ]] || prompt_value KLIPPER_USER "Linux account running Klipper:" ""
  [[ -n ${LOKI_HOST:-} ]] || prompt_value LOKI_HOST "Loki hostname or IPv4 address (without scheme or port):" ""
  [[ -n ${LOKI_PORT:-} ]] || prompt_value LOKI_PORT "Loki HTTP port:" "3100"
fi

[[ $KLIPPER_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || die "KLIPPER_USER must be a standard Linux username."
[[ $LOKI_HOST =~ ^[A-Za-z0-9.-]+$ ]] || die "LOKI_HOST must be a hostname or IPv4 address without a scheme or path."
[[ $LOKI_PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$LOKI_PORT >= 1 && 10#$LOKI_PORT <= 65535 )) ||
  die "LOKI_PORT must be a number from 1 to 65535."
INSTANCE_NAME="$(hostname)"
[[ $INSTANCE_NAME =~ ^[A-Za-z0-9._-]+$ ]] || die "Could not determine a valid hostname for the instance label."
getent passwd "$KLIPPER_USER" >/dev/null || die "No local account named '$KLIPPER_USER'."
export KLIPPER_USER LOKI_HOST LOKI_PORT INSTANCE_NAME

if (( ! apt_updated )); then
  apt-get update
fi
DEBIAN_FRONTEND=noninteractive apt-get install -y acl ca-certificates curl gettext-base gnupg

if [[ -z $CONFIG_TEMPLATE ]]; then
  CONFIG_TEMPLATE_TEMP="$(mktemp)"
  curl -fsSL \
    https://raw.githubusercontent.com/deister-engineering/klipper-fluent-bit/main/fluent-bit.conf \
    -o "$CONFIG_TEMPLATE_TEMP"
  CONFIG_TEMPLATE="$CONFIG_TEMPLATE_TEMP"
fi
[[ -r $CONFIG_TEMPLATE ]] || die "Cannot read config template: $CONFIG_TEMPLATE"

source /etc/os-release
codename="${VERSION_CODENAME:-}"
[[ $codename =~ ^[a-z0-9]+$ ]] || die "Cannot determine a valid OS release codename from /etc/os-release."
source_build=0
case "$dpkg_arch:$ID:$codename" in
  armhf:raspbian:trixie|armhf:debian:trixie)
    source_build=1
    ;;
  armhf:raspbian:buster|armhf:debian:buster|armhf:raspbian:bullseye|armhf:debian:bullseye|armhf:raspbian:bookworm|armhf:debian:bookworm)
    repository_distribution=raspbian
    ;;
  armhf:*)
    die "Fluent Bit's armhf packages support Raspberry Pi OS/Debian Buster, Bullseye, and Bookworm. Trixie is built from source; '$ID $codename' is not supported."
    ;;
  *:debian:*|*:raspbian:*)
    repository_distribution=debian
    ;;
  *:ubuntu:*)
    repository_distribution=ubuntu
    ;;
  *)
    die "Unsupported Linux distribution '$ID'. Use Debian, Ubuntu, or a Raspberry Pi OS armhf installation."
    ;;
esac

if (( source_build )); then
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    bison build-essential cmake flex libssl-dev libsystemd-dev libyaml-dev pkg-config

  BUILD_DIR="$(mktemp -d)"
  chown "$KLIPPER_USER" "$BUILD_DIR"
  runuser -u "$KLIPPER_USER" -- curl -fsSL \
    "https://github.com/fluent/fluent-bit/archive/refs/tags/v${FLUENT_BIT_VERSION}.tar.gz" \
    -o "$BUILD_DIR/fluent-bit.tar.gz"
  runuser -u "$KLIPPER_USER" -- tar -xzf "$BUILD_DIR/fluent-bit.tar.gz" -C "$BUILD_DIR"
  runuser -u "$KLIPPER_USER" -- cmake -S "$BUILD_DIR/fluent-bit-${FLUENT_BIT_VERSION}" \
    -B "$BUILD_DIR/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DFLB_RELEASE=On \
    -DFLB_IN_SYSTEMD=On \
    -DFLB_OUT_LOKI=On
  runuser -u "$KLIPPER_USER" -- cmake --build "$BUILD_DIR/build" --parallel 1
  cmake --install "$BUILD_DIR/build"

  fluent_bit_bin=/usr/local/bin/fluent-bit
  install -d -m 0755 /etc/systemd/system
  cat > /etc/systemd/system/fluent-bit.service <<'EOF'
[Unit]
Description=Fluent Bit
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/fluent-bit -c /etc/fluent-bit/fluent-bit.conf
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
else
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://packages.fluentbit.io/fluentbit.key |
    gpg --dearmor --yes -o /etc/apt/keyrings/fluentbit.gpg
  chmod 0644 /etc/apt/keyrings/fluentbit.gpg
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/fluentbit.gpg] https://packages.fluentbit.io/%s/%s %s main\n' \
    "$dpkg_arch" "$repository_distribution" "$codename" "$codename" \
    > /etc/apt/sources.list.d/fluent-bit.list

  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y fluent-bit

  installed_arch="$(dpkg-query -W -f='${Architecture}' fluent-bit)"
  [[ $installed_arch == "$dpkg_arch" ]] ||
    die "APT installed Fluent Bit for '$installed_arch' on a '$dpkg_arch' system; refusing to run an incompatible binary."

  if command -v fluent-bit >/dev/null 2>&1; then
    fluent_bit_bin="$(command -v fluent-bit)"
  elif [[ -x /opt/fluent-bit/bin/fluent-bit ]]; then
    fluent_bit_bin=/opt/fluent-bit/bin/fluent-bit
  else
    die "Fluent Bit was installed, but its executable could not be found."
  fi
fi

service_user="$(systemctl show fluent-bit.service --property=User --value)"
install -d -m 0755 /etc/fluent-bit /var/lib/fluent-bit /var/lib/fluent-bit/storage
if [[ -n $service_user && $service_user != root ]]; then
  id "$service_user" >/dev/null 2>&1 || die "Fluent Bit's systemd unit uses missing account '$service_user'."
  klipper_group="$(id -gn "$KLIPPER_USER")"
  groups_to_add=(adm systemd-journal)
  if [[ $klipper_group != adm && $klipper_group != systemd-journal ]]; then
    groups_to_add+=("$klipper_group")
  fi
  for group in "${groups_to_add[@]}"; do
    getent group "$group" >/dev/null || die "Required system group '$group' does not exist."
  done
  usermod -aG "$(IFS=,; printf '%s' "${groups_to_add[*]}")" "$service_user"
  klipper_home="$(getent passwd "$KLIPPER_USER" | cut -d: -f6)"
  [[ -d $klipper_home ]] || die "Klipper home directory does not exist: $klipper_home"
  setfacl -m "u:${service_user}:--x" "$klipper_home"
  chown "$service_user" /var/lib/fluent-bit /var/lib/fluent-bit/storage
fi

rendered_config="$(mktemp /etc/fluent-bit/fluent-bit.conf.XXXXXX)"
envsubst '${KLIPPER_USER} ${LOKI_HOST} ${LOKI_PORT} ${INSTANCE_NAME}' < "$CONFIG_TEMPLATE" > "$rendered_config"
"$fluent_bit_bin" --dry-run -c "$rendered_config"
chmod 0644 "$rendered_config"
mv -f -- "$rendered_config" "$FLUENT_BIT_CONFIG"
rendered_config=

systemctl enable fluent-bit
systemctl restart fluent-bit
if systemctl cat alloy.service >/dev/null 2>&1; then
  systemctl disable --now alloy
fi

printf 'Fluent Bit installed and configured. Check status with: systemctl status fluent-bit\n'
