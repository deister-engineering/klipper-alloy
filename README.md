# Klipper Fluent Bit deployment

### This is still in development and not ready for production use.

`install.sh` installs Fluent Bit from its official APT repository, renders
`fluent-bit.conf`, validates the configuration, and enables the Fluent Bit
systemd service. It supports Debian-based Klipper hosts using systemd on
`amd64`, `arm64`, and Raspberry Pi OS `armhf` (`armv7l`) systems.
On armhf Trixie, where Fluent Bit doesn't publish a compatible package, the
installer builds Fluent Bit 5.2.2 from source with the systemd input and Loki
output enabled. This requires build tools and can take several minutes; the
build runs with one job to limit memory use on Raspberry Pi hardware.

The installer prompts with `whiptail` for any missing `KLIPPER_USER`,
`LOKI_HOST`, or `LOKI_PORT` values. It installs `whiptail` if needed and
requires an interactive terminal when prompting. The Loki port prompt defaults
to `3100`. Set variables beforehand to skip their prompts. The installer must
run as root because it installs a system package, configures a system service,
and writes under `/etc` and `/var/lib`.

From a clone of this repository:

```bash
export KLIPPER_USER=pi
export LOKI_HOST=loki.example.com
sudo --preserve-env=KLIPPER_USER,LOKI_HOST,LOKI_PORT bash install.sh
```

For an interactive one-line install from GitHub:

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/deister-engineering/klipper-fluent-bit/main/install.sh)"
```

The remote installer downloads `fluent-bit.conf` from the same `main` branch.
Review the script before running it, or replace `main` with a pinned release or
commit for a reproducible installation. To skip prompts in the one-line
command, pass variables to `sudo env`, for example:

```bash
INSTALLER="$(curl -fsSL https://raw.githubusercontent.com/deister-engineering/klipper-fluent-bit/main/install.sh)" && sudo env KLIPPER_USER=pi LOKI_HOST=loki.example.com LOKI_PORT=3100 bash -c "$INSTALLER"
```

`LOKI_HOST` is a hostname or IPv4 address only (no scheme, port, or path).
The configuration sends Klipper, Moonraker, KlipperScreen, and Nginx log files
to Loki, along with `NetworkManager.service` messages and kernel wireless-driver
messages and standalone `wpa_supplicant` messages read from the systemd journal.
Kernel messages are selected by common Wi-Fi driver and subsystem names,
including `iwlwifi`, `brcmfmac`, `ath*`, `cfg80211`, `mac80211`, and `wlan*`.
Each file input stores its read offset under `/var/lib/fluent-bit`, and journal
inputs store their cursors there. Logs include a `host` label set from the
machine hostname. Loki outputs emit a lone `log` field as raw text instead of
wrapping it in JSON. Existing files and journal inputs start at their current
end when first collected.

Fluent Bit uses filesystem buffering under `/var/lib/fluent-bit/storage` and
retries Loki delivery without a retry limit, so queued logs survive service
restarts and network outages, including outages of several hours. The queue has
no time-based expiry; it retains data until Loki accepts it, subject to available
disk space and Fluent Bit's storage behavior.

If the Fluent Bit systemd service runs as a non-root account, the installer
adds it to the groups needed to read the journal and Klipper logs and grants
search-only ACL access on the Klipper home directory. On migration, Alloy is
disabled and stopped only after Fluent Bit has started successfully; the Alloy
package and its configuration are left installed.

The template expects the Klipper logs under
`/home/$KLIPPER_USER/printer_data/logs`. Review `fluent-bit.conf` before
deployment if your printer uses a different location.
