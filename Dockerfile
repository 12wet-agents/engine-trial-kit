# One image serves as the kit, the hardened worker and the proxy.
# docker:29.10.2-cli, pinned to its multi-platform index (linux/amd64 and linux/arm64 among others).
FROM docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439
RUN apk add --no-cache bash coreutils curl procps tinyproxy \
 && printf 'Port 8888\nListen 0.0.0.0\nTimeout 600\nMaxClients 100\nLogLevel Info\n' > /etc/tinyproxy/proxy.conf
COPY kit.sh battery.sh seccomp-minimal.json /kit/
# The files of the engine with limits (section 7); the kit builds that image from them on the machine's Docker.
COPY limits/ /kit/limits/
# Files copied from Windows may carry CRLF line ends.
RUN sed -i 's/\r$//' /kit/kit.sh /kit/battery.sh
ENTRYPOINT ["bash", "/kit/kit.sh"]
