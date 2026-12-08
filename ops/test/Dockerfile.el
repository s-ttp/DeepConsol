# Systemd-enabled RHEL-family image for ops/test/installer-test.sh:
# AlmaLinux *-init, Rocky Linux, Oracle Linux, or Red Hat UBI (ubi*-init).
ARG BASE=almalinux/9-init
FROM ${BASE}
# Red Hat UBI is real RHEL user space, but its free repos are a subset of a
# subscribed system's: they lack Valkey. Supply only that package from the
# matching AlmaLinux release (a rebuild of the same RHEL source), signed.
RUN . /etc/os-release \
 && if [ "$ID" = rhel ]; then v="${VERSION_ID%%.*}"; \
      printf '[alma-valkey]\nname=AlmaLinux %s AppStream (valkey only, installer test)\nbaseurl=https://repo.almalinux.org/almalinux/%s/AppStream/$basearch/os/\ngpgcheck=1\ngpgkey=https://repo.almalinux.org/almalinux/RPM-GPG-KEY-AlmaLinux-%s\nincludepkgs=valkey\n' "$v" "$v" "$v" > /etc/yum.repos.d/alma-valkey.repo; \
    fi \
 && dnf -q -y install systemd sudo iproute procps-ng hostname >/dev/null && dnf clean all \
 && useradd -m dev && echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev
CMD ["/usr/sbin/init"]
