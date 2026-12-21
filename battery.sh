#!/bin/bash
# Feature battery. Runs inside the worker container against the engine beside it:
#   docker exec -i -e ALPINE=... -e BUSYBOX=... <worker> bash -s < battery.sh
# Commands read stdin from /dev/null so that they do not consume the script bash reads from stdin.
A=$ALPINE
B=$BUSYBOX
cd /work && rm -rf bat && mkdir -p bat/ctx bat/site bat/rw && chmod 0777 bat/rw && cd bat || exit 1
echo hello-from-workspace > site/index.html
step() {
  n=$1; shift
  out=$(timeout -k 5 180 "$@" 2>&1 </dev/null); rc=$?
  if [ $rc = 0 ]; then echo "PASS $n"; else echo "FAIL $n (exit $rc)"; echo "$out" | tail -4 | sed 's/^/     /'; fi
}
step "publish 127.0.0.1:18080 with a read-only mount of the workspace" docker run -d --name web -p 127.0.0.1:18080:8080 -v /work/bat/site:/site:ro "$B" httpd -f -p 8080 -h /site
sleep 1
step "worker reaches 127.0.0.1:18080 and reads the mounted file" sh -c 'curl -sf -m 10 http://127.0.0.1:18080/index.html | grep -q hello-from-workspace'
step "read-only mount refuses a write" sh -c "! docker run --rm -v /work/bat/site:/site:ro $A sh -c 'echo x > /site/w'"
step "read-write mount: nested root writes into the workspace" docker run --rm -v /work/bat/rw:/rw "$A" sh -c 'echo w > /rw/by-root'
step "read-write mount: nested uid 1234 writes into the workspace" docker run --rm --user 1234:1234 -v /work/bat/rw:/rw "$A" sh -c 'echo w > /rw/by-1234'
echo "     owners seen by the worker:"; ls -ln /work/bat/rw | sed 's/^/     /'
step "docker exec" docker exec web sh -c 'id && cat /site/index.html'
printf 'FROM %s\nRUN echo built > /built.txt\n' "$A" > ctx/Dockerfile
step "docker build with a RUN step" docker build -q -t bat-build:1 ctx
printf 'FROM %s\nRUN apk add --no-cache curl\n' "$A" > ctx/Dockerfile.apk
step "docker build with apk add and no proxy is refused (no way out)" sh -c '! docker build --no-cache -q -t bat-apk:1 -f ctx/Dockerfile.apk ctx'
step "docker build with apk add through the proxy (build args)" docker build --no-cache -q -t bat-apk:2 --build-arg http_proxy=http://proxy:8888 --build-arg https_proxy=http://proxy:8888 -f ctx/Dockerfile.apk ctx
cat > compose.yaml <<EOF
services:
  web:
    image: $B
    command: httpd -f -p 8080 -h /site
    volumes: ["./site:/site:ro"]
    ports: ["127.0.0.1:18090:8080"]
    healthcheck: {test: ["CMD", "wget", "-qO-", "http://localhost:8080/index.html"], interval: 1s, retries: 20}
  client:
    image: $A
    command: sh -c "wget -qO- http://web:8080/index.html && sleep 600"
    depends_on: {web: {condition: service_healthy}}
EOF
step "compose up -d --wait (healthcheck, depends_on, fixed port)" docker compose -p bat up -d --wait
step "compose: client reached web by service name" sh -c 'docker compose -p bat logs client | grep -q hello-from-workspace'
step "compose: worker reaches the fixed port 127.0.0.1:18090" sh -c 'curl -sf -m 10 http://127.0.0.1:18090/index.html | grep -q hello-from-workspace'
step "compose down -v" docker compose -p bat down -v
docker rm -f web >/dev/null 2>&1
docker rmi bat-build:1 bat-apk:2 >/dev/null 2>&1
true
