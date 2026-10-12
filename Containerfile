# Pinned to a Fedora release so builds don't change underneath us.
# Bump deliberately; pin a digest once the image is stable.
FROM quay.io/fedora/fedora-bootc:46

# Packages, grouped by purpose in the notes below. One per line keeps diffs clean.
# Cockpit: cockpit-ws provides cockpit.socket, which the other cockpit packages need.
# Backup: restic, rclone
# Secrets: age (sops is installed separately below; Fedora 46 doesn't package it)
# Data: jq, yq
# Storage: e2fsprogs, smartmontools, nvme-cli
# Sharing: samba, samba-client
# Remote access: openssh-server
# Utilities: git, curl, wget, htop, bind-utils, iputils, iproute, tar, gzip, unzip
RUN dnf install -y \
        cockpit-ws \
        cockpit-system \
        cockpit-podman \
        restic \
        rclone \
        age \
        jq \
        yq \
        e2fsprogs \
        smartmontools \
        nvme-cli \
        samba \
        samba-client \
        openssh-server \
        git \
        curl \
        wget \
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

# sops from the upstream release, pinned and verified against its SHA-256 before install.
# Bump both values together when upgrading.
ARG SOPS_VERSION=v3.13.3
ARG SOPS_SHA256=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
RUN curl -fsSLo /tmp/sops "https://github.com/getsops/sops/releases/download/${SOPS_VERSION}/sops-${SOPS_VERSION}.linux.amd64" \
    && echo "${SOPS_SHA256}  /tmp/sops" | sha256sum -c - \
    && install -m 0755 /tmp/sops /usr/bin/sops \
    && rm -f /tmp/sops

# No host firewall. Filtering happens on the router in front of the VLAN.
# Masking (not just disabling) stops firewalld from starting even if a package pulls it in.
RUN systemctl mask firewalld.service

RUN systemctl enable \
        cockpit.socket \
        sshd.service \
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

# Enabled after the COPY, because the unit file comes from rootfs/.
RUN systemctl enable var-srv-data.mount

# Fail the build if the image is not a valid bootc image.
RUN bootc container lint
