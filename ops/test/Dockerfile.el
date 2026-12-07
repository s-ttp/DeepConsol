# Systemd-enabled RHEL-family image (AlmaLinux *-init) for ops/test/installer-test.sh.
ARG BASE=almalinux/9-init
FROM ${BASE}
RUN dnf -q -y install sudo iproute procps-ng hostname >/dev/null && dnf clean all \
 && useradd -m dev && echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev
CMD ["/usr/sbin/init"]
