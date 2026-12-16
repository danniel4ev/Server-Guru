# A bootable Ubuntu server: systemd, sshd, nothing hardened. Used by tests/run.sh.
ARG BASE=ubuntu:24.04
FROM ${BASE}
ENV container=docker DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y systemd systemd-sysv dbus openssh-server openssh-client sudo iproute2 iptables procps expect curl ca-certificates kmod udev util-linux python3-minimal \
 && rm -f /etc/machine-id && touch /etc/machine-id
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
