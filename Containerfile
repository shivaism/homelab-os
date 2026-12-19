# Tracks the latest Fedora release, so the weekly build moves to a new release when Fedora
# publishes one. The smoke test (scripts/smoke-test.sh) gates each publish, and greenboot
# rolls the server back if a boot or a required service fails. See the README, "Image
# builds", before changing this.
FROM quay.io/fedora/fedora-bootc:latest

# Packages, grouped by purpose in the notes below. One per line keeps diffs clean.
# Backup & sync: restic, rclone, rsync, sqlite (consistent sqlite3 .backup dumps)
# Time: chrony (TLS certificates and TOTP codes depend on an accurate clock)
# Admin & alerts: sudo, msmtp (email alerts), openssl (cert checks)
# Boot health: greenboot, greenboot-default-health-checks
# Data: jq
# Photos: perl-Image-ExifTool (capture dates), python3 (photos-ingest, photos-index, photos-review),
#         vips-tools and vips-heif (photo and HEIC thumbnails),
#         ffmpegthumbnailer (video thumbnails, for codecs Fedora's ffmpeg can decode)
# Storage: e2fsprogs, smartmontools, nvme-cli, exfatprogs (mkfs.exfat for cold-backup drives)
# Sharing: samba
# Firewall: nftables (host input filter; the router stays the main firewall)
# Remote access: openssh-server
# Shell: fish, ncurses (tic for Ghostty terminfo)
# Hardware: pciutils, usbutils
# Utilities: git, curl, htop, bind-utils, iputils, iproute, tar, gzip
#
# Install, remove unused services (Bluetooth, mDNS, legacy iptables, NFS/RPC/Kerberos),
# mask firewalld (the router filters, plus a small nftables input table), and purge dnf caches in one layer so
# caches and removed packages don't stay behind in earlier OCI layers.
RUN dnf install -y \
        restic \
        rclone \
        sqlite \
        chrony \
        sudo \
        jq \
        perl-Image-ExifTool \
        python3 \
        vips-tools \
        vips-heif \
        ffmpegthumbnailer \
        e2fsprogs \
        smartmontools \
        nvme-cli \
        exfatprogs \
        samba \
        nftables \
        rsync \
        openssh-server \
        fish \
        ncurses \
        pciutils \
        usbutils \
        git \
        curl \
        htop \
        bind-utils \
        openssl \
        msmtp \
        iputils \
        iproute \
        tar \
        gzip \
        greenboot \
        greenboot-default-health-checks \
    && dnf remove -y bluez avahi iptables-services nfs-utils nfs-common-utils nfsv3-client-utils rpcbind gssproxy \
    && dnf clean all \
    && systemctl mask firewalld.service \
    && rm -rf /var/cache/libX11 /var/cache/libdnf5 /var/lib/dnf/repos /var/log/dnf5.log \
        /var/lib/samba/drivers /var/cache/ldconfig/aux-cache

# The Beszel agent, the host metrics collector for the Beszel hub. CI resolves the newest
# release at least 7 days old (BESZEL_VERSION); manual builds without the arg fall back to
# releases/latest. Validates tag format, verifies the archive against the release checksum
# file, and installs it with clean ownership and mode.
ARG BESZEL_VERSION=""
RUN set -eux; \
    tag="${BESZEL_VERSION}"; \
    if [ -z "$tag" ]; then \
        tag="$(curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/henrygd/beszel/releases/latest)"; \
        tag="${tag##*/}"; \
    fi; \
    printf '%s\n' "$tag" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$' || { echo "unexpected beszel tag: $tag" >&2; exit 1; }; \
    ver="${tag#v}"; \
    base="https://github.com/henrygd/beszel/releases/download/${tag}"; \
    work="$(mktemp -d)"; \
    trap 'rm -rf "$work"' EXIT; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/checksums.txt" "${base}/beszel_${ver}_checksums.txt"; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/beszel-agent.tar.gz" "${base}/beszel-agent_linux_amd64.tar.gz"; \
    expected="$(awk '$2 == "beszel-agent_linux_amd64.tar.gz" || $2 == "*beszel-agent_linux_amd64.tar.gz" { print $1; exit }' "$work/checksums.txt")"; \
    [ -n "$expected" ]; \
    printf '%s  %s\n' "$expected" "$work/beszel-agent.tar.gz" | sha256sum -c -; \
    tar --no-same-owner --no-same-permissions -xzf "$work/beszel-agent.tar.gz" -C "$work" beszel-agent; \
    install -m 0755 -o root -g root "$work/beszel-agent" /usr/bin/beszel-agent; \
    echo "beszel-agent ${ver}"

# gotohp-cli, the Google Photos uploader. CI resolves the newest release at least 7 days old
# (GOTOHP_VERSION, through scripts/resolve-release-version.sh); manual builds without the arg fall
# back to releases/latest. The weekly rebuild is the only update channel, so bootc rollback covers
# it. Upstream publishes no signature: SHA256SUMS.txt guards against a corrupt download only.
ARG GOTOHP_VERSION=""
RUN set -eux; \
    tag="${GOTOHP_VERSION}"; \
    if [ -z "$tag" ]; then \
        tag="$(curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/xob0t/gotohp/releases/latest)"; \
        tag="${tag##*/}"; \
    fi; \
    printf '%s\n' "$tag" | grep -qE '^v[0-9]+(\.[0-9]+)*$' || { echo "unexpected gotohp tag: $tag" >&2; exit 1; }; \
    base="https://github.com/xob0t/gotohp/releases/download/${tag}"; \
    work="$(mktemp -d)"; \
    trap 'rm -rf "$work"' EXIT; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/SHA256SUMS.txt" "${base}/SHA256SUMS.txt"; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/gotohp-cli" "${base}/gotohp-cli_amd64"; \
    expected="$(awk '$2 == "gotohp-cli_amd64" || $2 == "*gotohp-cli_amd64" { print $1; exit }' "$work/SHA256SUMS.txt")"; \
    [ -n "$expected" ]; \
    printf '%s  %s\n' "$expected" "$work/gotohp-cli" | sha256sum -c -; \
    install -m 0755 -o root -g root "$work/gotohp-cli" /usr/bin/gotohp-cli; \
    gotohp-cli help >/dev/null; \
    echo "gotohp-cli ${tag}"

# Users are defined in rootfs/usr/lib/sysusers.d/ and created at boot, not here.
# The admin user, shiva, has passwordless sudo via /etc/sudoers.d/shiva (and stays in wheel
# for journal access). SSH keys come from rootfs/usr/share/homelab/ssh/authorised_keys/
# (see the README), and a local password for physical console break-glass login is set at install time.

# Repo-managed files: SSH policy, authorised keys, units, scripts and config.
COPY rootfs/ /

# Interactive shell (Fish + vendored Tide v6) and Ghostty terminfo, pulled at build time
# from shivaism/client-setup so shell config has a single source of truth.
COPY build-deps/client-setup/shared/fish/config.fish /etc/fish/config.fish
COPY build-deps/client-setup/shared/fish/conf.d/ /etc/fish/conf.d/
COPY build-deps/client-setup/shared/fish/functions/ /etc/fish/functions/
COPY build-deps/client-setup/shared/fish/completions/ /etc/fish/completions/
COPY build-deps/client-setup/shared/terminfo/xterm-ghostty.terminfo /tmp/xterm-ghostty.terminfo

# Finalise permissions, symlinks, enabled units, subordinate ID ranges, runtime cleanup,
# and bootc lint in a single layer.
RUN tic -x -o /usr/share/terminfo /tmp/xterm-ghostty.terminfo \
    && chmod 0440 /etc/sudoers.d/agent /etc/sudoers.d/shiva \
    && visudo -cf /etc/sudoers.d/agent \
    && visudo -cf /etc/sudoers.d/shiva \
    && ln -s /usr/libexec/homelab/homelab-upgrade /usr/bin/homelab-upgrade \
    && systemctl enable \
        sshd.service \
        nftables.service \
        chronyd.service \
        smartd.service \
        podman.socket \
        bootc-fetch-apply-updates.timer \
        greenboot-healthcheck.service \
        var-srv-data.mount \
        homelab-data-dirs.service \
        homelab-creds-sync.service \
        homelab-subuids.service \
        homelab-caddy-config.service \
        homelab-caddy-creds.service \
        homelab-cloudflared-creds.service \
        homelab-karakeep-creds.service \
        homelab-miniflux-creds.service \
        photos-review.service \
        homelab-photos-ingest.timer \
        homelab-photos-ingest.path \
        homelab-smart-alert.path \
        homelab-gotohp-upload.timer \
        homelab-health.timer \
        homelab-digest.timer \
        homelab-boot-report.service \
        homelab-upgrade-verify.service \
        homelab-vaultwarden-dump.timer \
        homelab-karakeep-dump.timer \
        homelab-miniflux-dump.timer \
        homelab-miniflux-summarise.timer \
        homelab-miniflux-star-sync.timer \
        homelab-miniflux-discovery.timer \
        homelab-karakeep-organise.timer \
        homelab-karakeep-prune.timer \
        homelab-restic-backup.timer \
        homelab-restic-check.timer \
        homelab-restic-drill.timer \
        homelab-router-backup.timer \
        homelab-oracle-backup.timer \
        beszel-agent.service \
    && /usr/libexec/homelab/subuids-sync \
    && systemctl --global enable podman-auto-update.timer \
    && (find /run /tmp -mindepth 1 -delete 2>/dev/null || true) \
    && bootc container lint
