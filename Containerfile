# Pinned to Fedora 45. The weekly build doesn't move to a new release, so this line
# changes only by hand, in a commit. The smoke test (scripts/smoke-test.sh) gates each
# publish, and greenboot rolls the server back if a boot or a required service fails.
# See the README, "Fedora release tracking", before changing this.
FROM quay.io/fedora/fedora-bootc:45

# Packages, grouped by purpose in the notes below. One per line keeps diffs clean.
# Cockpit: cockpit-ws provides cockpit.socket, which the other cockpit packages need.
# Backup: restic, rclone, sqlite (for consistent sqlite3 .backup dumps)
# Time: chrony (TLS certificates and TOTP codes depend on an accurate clock)
# Admin: sudo (for the shiva account)
# Data: jq
# Photos: perl-Image-ExifTool (capture dates), python3 (photos-review),
#         vips-tools and vips-heif (photo and HEIC thumbnails),
#         ffmpegthumbnailer (video thumbnails, for codecs Fedora's ffmpeg can decode)
# Storage: e2fsprogs, smartmontools, nvme-cli
# Sharing: samba, samba-client
# Remote access: openssh-server
# Hardware: pciutils, usbutils
# Utilities: git, curl, htop, bind-utils, iputils, iproute, tar, gzip
RUN dnf install -y \
        cockpit-ws \
        cockpit-system \
        cockpit-podman \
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
        samba \
        samba-client \
        rsync \
        inotify-tools \
        openssh-server \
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
    && dnf clean all

# The Beszel agent, the host metrics collector for the Beszel hub. Pinned to a release, and the
# archive is checked against the release's checksum before it is installed. To upgrade, change
# both values, and the hub's image tag in rootfs/etc/containers/systemd/users/903/beszel.container.
ARG BESZEL_VERSION=0.21.1
ARG BESZEL_AGENT_SHA256=3b6ee592632ec03b9a43312e99a40203a7b3d83fe40dd0c25acda1eb915ea7c0
RUN curl -fsSL -o /tmp/beszel-agent.tar.gz \
        "https://github.com/henrygd/beszel/releases/download/v${BESZEL_VERSION}/beszel-agent_linux_amd64.tar.gz" \
    && echo "${BESZEL_AGENT_SHA256}  /tmp/beszel-agent.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/beszel-agent.tar.gz -C /usr/bin beszel-agent \
    && rm -f /tmp/beszel-agent.tar.gz

# No host firewall. Filtering happens on the router in front of the VLAN.
# Masking (not just disabling) stops firewalld from starting even if a package pulls it in.
RUN systemctl mask firewalld.service

# Remove services the server doesn't use: Bluetooth, mDNS (avahi), the legacy iptables
# service (ip6tables), and NFS (with its RPC and Kerberos helpers). Podman and the host
# firewall rules use nftables, which stays. mdadm and lvm2 stay: the disk tools need them.
RUN dnf remove -y bluez avahi iptables-services nfs-utils nfs-common-utils nfsv3-client-utils rpcbind gssproxy && dnf clean all

# Users are defined in rootfs/usr/lib/sysusers.d/ and created at boot, not here.
# The admin user, shiva, is in wheel for sudo. No password is set in the image.
# SSH keys come from rootfs/usr/share/homelab/ssh/authorized_keys/ (see the README),
# and the sudo password is set at install time.

# Repo-managed files: SSH policy, authorized keys, units, scripts and config.
COPY rootfs/ /

# The sudoers file must be 0440, which git can't store, so set it here and check it parses.
RUN chmod 0440 /etc/sudoers.d/agent && visudo -cf /etc/sudoers.d/agent

# /usr is read-only on the running system, so the short command name is linked at build
# time. A tmpfiles rule can't create it at boot.
RUN ln -s /usr/libexec/homelab/homelab-upgrade /usr/bin/homelab-upgrade

# Enabled after the COPY, because some of these unit files come from rootfs/.
RUN systemctl enable \
        cockpit.socket \
        sshd.service \
        chronyd.service \
        smartd.service \
        podman.socket \
        bootc-fetch-apply-updates.timer \
        greenboot-healthcheck.service \
        var-srv-data.mount \
        homelab-data-dirs.service \
        homelab-caddy-config.service \
        homelab-caddy-creds.service \
        photos-review.service \
        homelab-photos-ingest.timer \
        homelab-health.timer \
        homelab-digest.timer \
        homelab-boot-report.service \
        homelab-upgrade-verify.service \
        homelab-vaultwarden-dump.timer \
        homelab-restic-backup.timer \
        homelab-restic-check.timer \
        homelab-router-backup.timer \
        homelab-router-drift.timer \
        beszel-agent.service

# Rootless containers need a range of subordinate user IDs. useradd normally sets
# these, but the caddy user is created at boot by sysusers, so its range is listed
# here. The range sits well away from the ranges useradd gives normal users.
RUN printf 'caddy:2000000:65536\n' >> /etc/subuid \
    && printf 'caddy:2000000:65536\n' >> /etc/subgid \
    && printf 'vaultwarden:2065536:65536\n' >> /etc/subuid \
    && printf 'vaultwarden:2065536:65536\n' >> /etc/subgid \
    && printf 'beszel:2131072:65536\n' >> /etc/subuid \
    && printf 'beszel:2131072:65536\n' >> /etc/subgid

# Podman's auto-update also runs for rootless containers. Enabling the user timer
# globally turns it on for every user, including caddy.
RUN systemctl --global enable podman-auto-update.timer

# Remove build leftovers that lint reports: dnf and cockpit runtime files, logs
# and caches. None of them belong in the image.
RUN rm -rf /var/cache/libX11 /var/cache/libdnf5 /var/lib/dnf/repos /var/log/dnf5.log \
        /var/lib/samba/drivers /var/cache/ldconfig/aux-cache \
    && find /run /tmp -mindepth 1 -delete 2>/dev/null || true

# Fail the build if the image is not a valid bootc image.
RUN bootc container lint
