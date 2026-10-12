# Pinned to a Fedora release so builds don't change underneath us.
# Bump deliberately; pin a digest once the image is stable.
FROM quay.io/fedora/fedora-bootc:46

# Packages, grouped by purpose in the notes below. One per line keeps diffs clean.
# Cockpit: cockpit-ws provides cockpit.socket, which the other cockpit packages need.
# Backup: restic, rclone. Secrets: age, sops. Data: jq, yq.
# Storage: e2fsprogs, smartmontools, nvme-cli. Sharing: samba, samba-client.
# Remote access: openssh-server. Utilities: git, curl, wget, htop, bind-utils,
# iputils, iproute, tar, gzip, unzip.
RUN dnf install -y \
        cockpit-ws \
        cockpit-system \
        cockpit-podman \
        restic \
        rclone \
        age \
        sops \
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
    && dnf clean all

# No host firewall. Filtering happens on the router in front of the VLAN.
# Masking (not just disabling) stops firewalld from starting even if a package pulls it in.
RUN systemctl mask firewalld.service

RUN systemctl enable \
        cockpit.socket \
        sshd.service \
        smartd.service \
        podman.socket \
        bootc-fetch-apply-updates.timer

# Admin user, in wheel for sudo. No password is set in the image.
# Add SSH keys and the sudo password at install time.
RUN useradd -m -G wheel shiva

# Fail the build if the image is not a valid bootc image.
RUN bootc container lint
