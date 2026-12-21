# The engine with limits: Debian with the user-level systemd and its session bus, and Docker's rootless programs.
# A short root start step (start.sh) hands a cgroup subtree to uid 1000 and gives up root; then systemd --user and
# rootless dockerd under it run as uid 1000, with the systemd cgroup driver, so that limits per nested container apply.
# Both images are pinned by the digest of a multi-platform index (linux/amd64 and linux/arm64 among others);
# the build takes each one's image for the machine's processor.
FROM docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9 AS dind
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      systemd dbus dbus-user-session uidmap slirp4netns iptables procps ca-certificates libcap2-bin iproute2 util-linux \
    && rm -rf /var/lib/apt/lists/*
COPY --from=dind /usr/local/bin/dockerd /usr/local/bin/docker /usr/local/bin/docker-init /usr/local/bin/docker-proxy \
     /usr/local/bin/rootlesskit /usr/local/bin/runc /usr/local/bin/containerd-shim-runc-v2 /usr/local/bin/ctr /usr/local/bin/
COPY docker.service /home/rootless/.config/systemd/user/docker.service
COPY dockerd.env /etc/engine/dockerd.env
COPY start.sh /usr/local/sbin/start.sh
# Files copied from Windows may carry CRLF line ends.
RUN set -eu; sed -i 's/\r$//' /usr/local/sbin/start.sh /home/rootless/.config/systemd/user/docker.service /etc/engine/dockerd.env; \
    chmod 0755 /usr/local/sbin/start.sh; chmod 0644 /etc/engine/dockerd.env; \
    # newuidmap and newgidmap keep only the one file capability each needs; no setuid file stays in the image
    chmod u-s /usr/bin/newuidmap /usr/bin/newgidmap; setcap cap_setuid+ep /usr/bin/newuidmap; setcap cap_setgid+ep /usr/bin/newgidmap; \
    useradd -m -u 1000 -s /bin/bash rootless; echo 'rootless:100000:65536' > /etc/subuid; echo 'rootless:100000:65536' > /etc/subgid; \
    mkdir -p /home/rootless/.config/systemd/user/default.target.wants /home/rootless/.local/share/docker; \
    ln -s ../docker.service /home/rootless/.config/systemd/user/default.target.wants/docker.service; \
    chown -R 1000:1000 /home/rootless; \
    # made here, so that the engine needs no tmpfs and no CAP_CHOWN; the directory tells systemd --user it may run
    mkdir -p -m 0700 /run/user/1000; chown 1000:1000 /run/user/1000; mkdir -p /run/systemd/system; \
    find / -xdev -perm -4000 -type f -exec chmod u-s {} +; \
    echo "setuid files left: $(find / -xdev -perm -4000 -type f | wc -l)"; getcap /usr/bin/newuidmap /usr/bin/newgidmap
USER 1000
ENTRYPOINT ["/usr/local/sbin/start.sh"]
