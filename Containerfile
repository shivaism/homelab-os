# Pinned to a Fedora release so builds don't change underneath us.
# Bump deliberately; pin a digest once the image is stable.
FROM quay.io/fedora/fedora-bootc:46

# Cockpit web console. cockpit-ws provides cockpit.socket.
# It starts on socket activation, so it uses no RAM while idle.
RUN dnf install -y \
        cockpit-ws \
        cockpit-system \
        cockpit-podman \
        firewalld \
        openssh-server \
    && dnf clean all

# Firewall stays on. Open only the ports you need in the host configuration.
RUN systemctl enable \
        cockpit.socket \
        firewalld.service \
        sshd.service \
        podman-auto-update.timer

# Admin user, in the wheel group for sudo. The account gets no password
# in the image. SSH keys and the sudo password are set at install time.
RUN useradd -m -G wheel core

# Fail the build if the image is not a valid bootc image.
RUN bootc container lint
