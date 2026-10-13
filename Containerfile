# Pinned to a Fedora release so builds don't change underneath us.
# Bump deliberately; pin a digest once the image is stable.
FROM quay.io/fedora/fedora-bootc:44

# Packages, grouped by purpose in the notes below. One per line keeps diffs clean.
# Cockpit: cockpit-ws provides cockpit.socket, which the other cockpit packages need.
# Backup: restic, rclone, sqlite (for consistent sqlite3 .backup dumps)
# Time: chrony (TLS certificates and TOTP codes depend on an accurate clock)
# Admin: sudo (for the shiva account)
# Data: jq, perl-Image-ExifTool (reads capture dates for photos-ingest)
# Storage: e2fsprogs, smartmontools, nvme-cli
# Sharing: samba, samba-client
# Remote access: openssh-server
# Hardware: pciutils, usbutils
# Utilities: git, curl, htop, bind-utils, iputils, iproute, tar, gzip, unzip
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
        ImageMagick \
        libheif-tools \
        e2fsprogs \
        smartmontools \
        nvme-cli \
        samba \
        samba-client \
        openssh-server \
        pciutils \
        usbutils \
        git \
        curl \
        htop \
        bind-utils \
        iputils \
        iproute \
        tar \
        gzip \
        unzip \
        greenboot \
        greenboot-default-health-checks \
    && dnf clean all

# No host firewall. Filtering happens on the router in front of the VLAN.
# Masking (not just disabling) stops firewalld from starting even if a package pulls it in.
RUN systemctl mask firewalld.service

RUN systemctl enable \
        cockpit.socket \
        sshd.service \
        chronyd.service \
        smartd.service \
        podman.socket \
        bootc-fetch-apply-updates.timer \
        greenboot-healthcheck.service

# Admin user, in wheel for sudo. No password is set in the image.
# SSH keys come from rootfs/usr/share/homelab/ssh/authorized_keys/ (see the README).
# The sudo password is set at install time.
RUN useradd -m -G wheel shiva

# Repo-managed files: SSH policy, authorized keys, and the data disk mount.
COPY rootfs/ /

# Enabled after the COPY, because these unit files come from rootfs/.
RUN systemctl enable var-srv-data.mount photos-review.service

# Fail the build if the image is not a valid bootc image.
RUN bootc container lint
