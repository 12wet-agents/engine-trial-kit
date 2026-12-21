#!/bin/bash
# Engine trial kit. Runs inside its own container, which is given the machine's Docker socket.
# The result goes to standard output as plain ASCII text; progress goes to standard error.
set -u
export LC_ALL=C

P=engine-trial
LABEL=engine-trial=1
NET=$P-attempt
OUT=$P-egress
PROXY=$P-proxy
WORKER=$P-worker
ENGINE=$P-engine
INIT=$P-init
PIDS=$P-pids
WS=$P-ws
SOCK=$P-sock
STORE=$P-store
VARLIB=$P-varlib
ENGINE2=$P-engine2
STORE2=$P-store2
LIMITS_IMAGE=engine-trial-limits   # built by the kit from /kit/limits (section 7)

# Every image is pinned by the digest of a multi-platform index that lists linux/amd64 and linux/arm64.
ENGINE_IMAGE='docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9'
ALPINE='alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2'
BUSYBOX='busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028'

# The minimal option set of the engine container. The filter file is read by the docker command in this container.
MINIMAL=(--security-opt seccomp=/kit/seccomp-minimal.json --security-opt systempaths=unconfined
  --device /dev/net/tun --cap-drop ALL --cap-add SETUID --cap-add SETGID)
# The engine with limits adds these to the minimal set: its start step runs as root of the container for a moment.
LIMITS_OPTS=(--user 0 --security-opt writable-cgroups=true)
PROXY_ENV=(-e HTTP_PROXY=http://proxy:8888 -e HTTPS_PROXY=http://proxy:8888 -e NO_PROXY=localhost,127.0.0.1
  -e http_proxy=http://proxy:8888 -e https_proxy=http://proxy:8888 -e no_proxy=localhost,127.0.0.1)

CREATED=/run/engine-trial-created   # one line per object: <kind> <name>, written before the object is created
STATE=/run/engine-trial-state       # results the RESULT line is built from
START=$(date +%s)
BODY_END=$((START + 1380))          # the steps stop after 23 minutes
WATCHDOG_AFTER=1395                 # then the clean-up runs, each command limited, within the 25 minutes
if [ "${ENGINE_TRIAL_SELFTEST:-}" = short-limit ]; then BODY_END=$((START + 60)); WATCHDOG_AFTER=15; fi
CLEAN_END=$((START + WATCHDOG_AFTER + 90))

note() { echo "[kit $(( $(date +%s) - START ))s] $*" >&2; }
heading() { echo; echo "== $*"; note "$*"; }
state() { echo "$1=$2" >> "$STATE"; }
record() { echo "$1 $2" >> "$CREATED"; }

# t <seconds> <command...>: runs the command with a time limit that never passes the end of the steps.
t() {
  local lim=$1; shift
  local rem=$(( BODY_END - $(date +%s) ))
  (( rem < lim )) && lim=$rem
  if (( lim < 1 )); then echo "(skipped: the kit's time limit is reached)"; return 124; fi
  timeout -k 5 "$lim" "$@"
}

# tc <seconds> <command...>: the same for the clean-up, which ends within the 25 minutes.
tc() {
  local lim=$1; shift
  local rem=$(( CLEAN_END - $(date +%s) ))
  (( rem < lim )) && lim=$rem
  (( lim < 1 )) && return 124
  timeout -k 2 "$lim" "$@"
}

# ---------------------------------------------------------------- refusal

leftovers() {
  {
    timeout 20 docker ps -a --format 'container {{.Names}}'
    timeout 20 docker network ls --format 'network {{.Name}}'
    timeout 20 docker volume ls --format 'volume {{.Name}}'
  } 2>/dev/null | awk -v p="^$P-" '$2 ~ p'
}

refuse_if_leftovers() {
  if ! timeout 30 docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then
    {
      echo "STOPPED: the kit cannot reach Docker through /var/run/docker.sock."
      echo "Start Docker Desktop, then run the kit again exactly as the README says."
      echo "If Docker Desktop's Enhanced Container Isolation is on, it blocks the socket; this kit needs it off."
    } | tee /dev/stderr
    return 1
  fi
  local found
  found=$(leftovers)
  [ -z "$found" ] && return 0
  {
    echo "STOPPED: objects named $P-... already exist, from an earlier run of this kit."
    echo "The kit runs only when none exist. Remove them with these commands, then run the kit again:"
    echo "$found" | while read -r kind name; do
      case $kind in
        container) echo "  docker rm -f -v $name" ;;
        network) echo "  docker network rm $name" ;;
        volume) echo "  docker volume rm $name" ;;
      esac
    done
    echo "(remove the containers first, then the volumes and networks)"
  } | tee /dev/stderr
  return 1
}

# ---------------------------------------------------------------- 1. facts

facts() {
  heading "1. Facts"
  echo "docker client (inside the kit) and server versions:"
  t 30 docker version --format '  client={{.Client.Version}} server={{.Server.Version}} server-api={{.Server.APIVersion}}' 2>&1
  echo "docker info:"
  t 30 docker info --format '  operating system: {{.OperatingSystem}}
  kernel version: {{.KernelVersion}}
  architecture: {{.Architecture}}
  security options: {{json .SecurityOptions}}
  cgroup driver: {{.CgroupDriver}}, cgroup version: {{.CgroupVersion}}
  storage driver: {{.Driver}}
  CPUs: {{.NCPU}}
  memory (bytes): {{.MemTotal}}' 2>&1
}

# ---------------------------------------------------------------- 2. base

base() {
  heading "2. The base: networks, proxy, hardened worker"
  SELF=$(docker inspect -f '{{.Image}}' "$HOSTNAME" 2>/dev/null)
  [ -n "$SELF" ] || SELF=engine-trial-kit
  echo "image of the worker and proxy: the kit's own image"
  note "pulling the engine image (about 130 MB) if it is not here yet"
  if out=$(t 420 docker pull -q "$ENGINE_IMAGE" 2>&1); then echo "engine image pulled: $ENGINE_IMAGE"
  else echo "FAIL: pulling the engine image $ENGINE_IMAGE"; echo "$out" | tail -5; return 1; fi

  record network "$NET"
  if out=$(t 60 docker network create --label "$LABEL" --internal -o com.docker.network.bridge.gateway_mode_ipv4=isolated "$NET" 2>&1); then
    echo "network $NET: internal, isolated gateway mode"
  else
    echo "the isolated gateway mode was refused: $(echo "$out" | tail -1)"
    t 30 docker network rm "$NET" >/dev/null 2>&1
    if out=$(t 60 docker network create --label "$LABEL" --internal "$NET" 2>&1); then
      echo "network $NET: plain --internal (fallback)"; state network plain-internal
    else echo "FAIL: network create: $out"; return 1; fi
  fi
  record network "$OUT"
  t 60 docker network create --label "$LABEL" "$OUT" >/dev/null 2>&1 || { echo "FAIL: network create $OUT"; return 1; }

  record container "$PROXY"
  if ! out=$(t 60 docker create --name "$PROXY" --label "$LABEL" --network "$NET" --network-alias proxy \
      --user tinyproxy --cap-drop ALL --security-opt no-new-privileges:true --read-only \
      --memory 256m --pids-limit 512 --entrypoint tinyproxy "$SELF" -d -c /etc/tinyproxy/proxy.conf 2>&1) ||
     ! out=$(t 60 docker network connect "$OUT" "$PROXY" 2>&1) ||
     ! out=$(t 60 docker start "$PROXY" 2>&1); then
    echo "FAIL: proxy: $(echo "$out" | tail -3)"; return 1
  fi
  echo "proxy: up, on $NET (alias proxy) and $OUT"

  for v in "$WS" "$SOCK"; do record volume "$v"; t 60 docker volume create --label "$LABEL" "$v" >/dev/null || return 1; done
  record container "$INIT"
  t 120 docker run --rm --name "$INIT" --label "$LABEL" --network none -v "$WS:/work" -v "$SOCK:/sock" \
    --entrypoint sh "$SELF" -c 'touch /work/.keep && chown -R 1000:1000 /work /sock && chmod 0700 /sock' 2>&1 ||
    { echo "FAIL: preparing the volumes"; return 1; }

  record container "$WORKER"
  if ! out=$(t 60 docker run -d --name "$WORKER" --label "$LABEL" --network "$NET" \
      --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges:true --read-only --init \
      --tmpfs /tmp:size=536870912,mode=1777,exec \
      --memory 2147483648 --memory-swap 2147483648 --cpus 2 --pids-limit 1024 \
      -v "$WS:/work" -v "$SOCK:/sock" -w /work \
      -e HOME=/tmp/home -e DOCKER_HOST=unix:///sock/docker.sock "${PROXY_ENV[@]}" \
      --entrypoint sleep "$SELF" 86400 2>&1); then
    echo "FAIL: worker: $(echo "$out" | tail -3)"; return 1
  fi
  echo "worker: up"
  echo "worker's identity, capability, no-new-privileges and filter lines:"
  t 30 docker exec "$WORKER" sh -c 'id; grep -E "CapEff|CapBnd|NoNewPrivs|Seccomp:" /proc/self/status' 2>&1 | sed 's/^/  /'
  t 30 docker inspect -f '  user={{.Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{.HostConfig.CapDrop}} secopt={{.HostConfig.SecurityOpt}} apparmor={{.AppArmorProfile}} memory={{.HostConfig.Memory}}' "$WORKER" 2>&1
  local code
  code=$(t 40 docker exec "$WORKER" sh -c 'curl -s -m 30 -o /dev/null -w "%{http_code}" https://example.com' 2>&1)
  echo "worker reaches https://example.com through the proxy: HTTP $code"
  code=$(t 20 docker exec "$WORKER" sh -c 'curl -s --noproxy "*" -m 8 -o /dev/null -w "%{http_code}" https://example.com; echo " (exit $?)"' 2>&1)
  echo "worker without the proxy (expect no way out): HTTP $code"
  return 0
}

# ---------------------------------------------------------------- 3. engine

stop_engine() {
  t 60 docker rm -f -v "$ENGINE" >/dev/null 2>&1
  t 30 docker volume rm "$STORE" "$VARLIB" >/dev/null 2>&1
  t 30 docker exec "$WORKER" sh -c 'rm -rf /sock/* /sock/.[!.]* 2>/dev/null' >/dev/null 2>&1
  true
}

# try_engine <name> <extra options...>: starts the engine with the minimal set plus the extras; 0 when a nested container ran
try_engine() {
  local name=$1; shift
  stop_engine
  echo
  echo "-- engine, minimal set plus: ${*:-nothing}"
  note "engine: minimal set plus ${*:-nothing}"
  local v
  for v in "$STORE" "$VARLIB"; do record volume "$v"; t 60 docker volume create --label "$LABEL" "$v" >/dev/null 2>&1; done
  local args=(dockerd --host=unix:///sock/docker.sock)
  [ "${ENGINE_TRIAL_SELFTEST:-}" = engine-fails ] && args+=(--kit-selftest-no-such-flag)
  record container "$ENGINE"
  local out
  if ! out=$(t 120 docker run -d --name "$ENGINE" --label "$LABEL" --network "container:$WORKER" \
      --memory 2147483648 --memory-swap 2147483648 \
      -v "$STORE:/home/rootless/.local/share/docker" -v "$VARLIB:/var/lib/docker" -v "$WS:/work" -v "$SOCK:/sock" \
      -e DOCKER_TLS_CERTDIR= "${PROXY_ENV[@]:0:6}" \
      "${MINIMAL[@]}" "$@" "$ENGINE_IMAGE" "${args[@]}" 2>&1); then
    echo "the engine container did not start:"; echo "$out" | tail -5 | sed 's/^/  /'
    return 1
  fi
  t 30 docker inspect -f '  engine container: apparmor={{.AppArmorProfile}} secopt=[{{range .HostConfig.SecurityOpt}}{{if eq (printf "%.8s" .) "seccomp="}} seccomp=(the kit filter file){{else}} {{.}}{{end}}{{end}} ] capadd={{.HostConfig.CapAdd}}' "$ENGINE" 2>&1
  local begin=$EPOCHREALTIME up=0 i
  for i in $(seq 1 120); do
    if t 10 docker exec "$WORKER" docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then up=1; break; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$ENGINE" 2>/dev/null)" = true ] || break
    (( $(date +%s) >= BODY_END )) && break
    sleep 0.5
  done
  local secs
  secs=$(awk -v a="$EPOCHREALTIME" -v b="$begin" 'BEGIN{printf "%.1f", a-b}')
  if [ $up = 1 ]; then
    echo "engine up: yes, it answered on the socket after ${secs}s"
    t 30 docker exec "$WORKER" docker info --format '  nested engine: server={{.ServerVersion}} storage={{.Driver}} cgroupdriver={{.CgroupDriver}} secopts={{json .SecurityOptions}}' 2>&1
    echo "first nested container (pulls alpine through the proxy):"
    out=$(t 240 docker exec "$WORKER" docker run --rm "$ALPINE" sh -c 'id; echo nested-ok' 2>&1)
    echo "$out" | tail -4 | sed 's/^/  /'
    if echo "$out" | grep -q nested-ok; then return 0; fi
    echo "the first nested container did not run"
  else
    echo "engine up: no, after ${secs}s (running=$(docker inspect -f '{{.State.Running}}' "$ENGINE" 2>/dev/null), exit code=$(docker inspect -f '{{.State.ExitCode}}' "$ENGINE" 2>/dev/null))"
  fi
  echo "engine log lines with an error:"
  t 30 docker logs "$ENGINE" 2>&1 | grep -iE 'error|fail|denied|not permitted|unknown flag' | tail -15 | cut -c1-300 | sed 's/^/  /'
  return 1
}

engine() {
  heading "3. The engine"
  state engine no
  local extra
  for extra in "" "--security-opt apparmor=unconfined" "--security-opt apparmor=rootlesskit"; do
    # shellcheck disable=SC2086
    if try_engine case $extra; then
      state engine yes
      state options "${extra:-none}"
      return 0
    fi
  done
  state options "none of the three worked"
  echo
  echo "the engine did not come up with any of the three option sets; sections 4 to 6 are skipped"
  return 1
}

# ---------------------------------------------------------------- 4. battery

battery() {
  heading "4. Feature battery"
  local log=/run/engine-trial-battery
  t 480 docker exec -i -e ALPINE="$ALPINE" -e BUSYBOX="$BUSYBOX" "$WORKER" bash -s < /kit/battery.sh 2>&1 | tee "$log"
  local passed total
  passed=$(grep -c '^PASS ' "$log")
  total=13
  state battery "$passed/$total"
  echo "battery: $passed of $total passed"
}

# ---------------------------------------------------------------- 5. processes

processes() {
  heading "5. Where nested processes run"
  t 120 docker exec "$WORKER" docker run -d --name kit-root "$ALPINE" sleep 3001 >/dev/null 2>&1
  t 60 docker exec "$WORKER" docker run -d --name kit-user --user 1234:1234 "$ALPINE" sleep 3002 >/dev/null 2>&1
  sleep 2
  local epid
  epid=$(docker inspect -f '{{.State.Pid}}' "$ENGINE" 2>/dev/null)
  echo "processes in the engine container's tree, as the machine's Docker sees them (--pid host):"
  record container "$PIDS"
  t 60 docker run --rm --name "$PIDS" --label "$LABEL" --pid host --network none --entrypoint ps "$SELF" -eo uid=,pid=,ppid=,args= 2>&1 |
    awk -v root="$epid" '
      { uid[$2]=$1; ppid[$2]=$3; line=""; for (i=4;i<=NF;i++) line=line (i>4?" ":"") $i; cmd[$2]=line; order[n++]=$2 }
      END {
        printf "  %-8s %-8s %s\n", "UID", "PID", "COMMAND"; shown=0
        for (k=0;k<n;k++) { p=order[k]; q=p; inside=0
          for (d=0; d<64 && q!="" && q!=0; d++) { if (q==root) { inside=1; break } q=ppid[q] }
          if (!inside) continue
          c=cmd[p]
          if (c ~ /^sleep 300[12]$/ || c ~ /rootlesskit/ || c ~ /(^|\/)dockerd( |$)/) { printf "  %-8s %-8s %s\n", uid[p], p, substr(c,1,140); shown++ }
        }
        if (!shown) printf "  (no matching process found under the engine container, pid %s, among %d processes listed)\n", root, n
      }'
  echo "(sleep 3001 runs as nested root, sleep 3002 as nested uid 1234)"
  t 60 docker exec "$WORKER" docker rm -f kit-root kit-user >/dev/null 2>&1
}

# ---------------------------------------------------------------- 6. limits

limits() {
  heading "6. Limits and privileged mode"
  t 30 docker exec "$WORKER" docker info --format 'nested engine: cgroup driver={{.CgroupDriver}} cgroup version={{.CgroupVersion}}' 2>&1
  local m
  m=$(t 120 docker exec "$WORKER" docker run --rm -m 64m "$ALPINE" cat /sys/fs/cgroup/memory.max 2>&1 | tail -2 | tr '\n' ' ')
  echo "nested docker run -m 64m sees memory.max = $m"
  echo "engine container's own memory.max: $(t 30 docker exec "$ENGINE" cat /sys/fs/cgroup/memory.max 2>&1)"
  echo "nested docker run --privileged: $(t 120 docker exec "$WORKER" docker run --rm --privileged "$ALPINE" sh -c 'echo accepted' 2>&1 | tail -1 | cut -c1-240)"
}

# ---------------------------------------------------------------- 7. engine with limits

stop_engine2() {
  t 60 docker rm -f -v "$ENGINE2" >/dev/null 2>&1
  t 30 docker volume rm "$STORE2" >/dev/null 2>&1
  t 30 docker exec "$WORKER" sh -c 'rm -rf /sock/* /sock/.[!.]* 2>/dev/null' >/dev/null 2>&1
  true
}

# engine2_errors: the start step's output and the error lines of the user manager and dockerd
engine2_errors() {
  echo "start step output (the container's log, last lines):"
  t 30 docker logs "$ENGINE2" 2>&1 | tail -15 | cut -c1-300 | sed 's/^/  /'
  local log
  if [ "$(docker inspect -f '{{.State.Running}}' "$ENGINE2" 2>/dev/null)" = true ]; then
    echo "user manager's view of the engine service:"
    t 30 docker exec -u 1000 -e XDG_RUNTIME_DIR=/run/user/1000 -e DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$ENGINE2" \
      sh -c 'systemctl --user is-system-running; systemctl --user --no-pager status docker.service 2>&1 | head -6' 2>&1 | cut -c1-200 | sed 's/^/  /'
    log=$(t 30 docker exec -u 1000 "$ENGINE2" cat /run/user/1000/docker.service.log 2>&1)
  else
    log=$(t 30 docker cp "$ENGINE2:/run/user/1000/docker.service.log" - 2>&1 | tr -d '\000')
  fi
  echo "dockerd log lines with an error:"
  echo "$log" | grep -iE 'error|fail|denied|not permitted|read-only' | grep -v 'level=info' | tail -15 | cut -c1-300 | sed 's/^/  /'
}

# try_engine2 <extra options...>: starts the engine with limits; 0 when a nested container ran,
# 2 when the option writable-cgroups was refused, 1 otherwise
try_engine2() {
  stop_engine2
  echo
  echo "-- engine with limits: minimal set, ${LIMITS_OPTS[*]}, plus: ${*:-nothing}"
  note "engine with limits: plus ${*:-nothing}"
  record volume "$STORE2"
  t 60 docker volume create --label "$LABEL" "$STORE2" >/dev/null 2>&1
  local entry=() cmd=()
  if [ "${ENGINE_TRIAL_SELFTEST:-}" = engine-fails ]; then
    entry=(--entrypoint sh); cmd=(-c 'echo "start: self-test, the start step fails"; exit 1')
  fi
  record container "$ENGINE2"
  local out
  if ! out=$(t 120 docker run -d --name "$ENGINE2" --label "$LABEL" --network "container:$WORKER" \
      --memory 2147483648 --memory-swap 2147483648 \
      -v "$STORE2:/home/rootless/.local/share/docker" -v "$WS:/work" -v "$SOCK:/sock" \
      "${MINIMAL[@]}" "${LIMITS_OPTS[@]}" "$@" "${entry[@]}" "$LIMITS_IMAGE" "${cmd[@]}" 2>&1); then
    echo "the engine container did not start:"; echo "$out" | tail -5 | cut -c1-400 | sed 's/^/  /'
    if echo "$out" | grep -qi 'writable-cgroups'; then
      echo "option writable-cgroups: refused: $(echo "$out" | grep -i 'writable-cgroups' | tail -1 | cut -c1-400)"
      return 2
    fi
    return 1
  fi
  echo "option writable-cgroups: accepted (the container was created and started)"
  t 30 docker inspect -f '  engine container: user={{.Config.User}} apparmor={{.AppArmorProfile}} secopt=[{{range .HostConfig.SecurityOpt}}{{if eq (printf "%.8s" .) "seccomp="}} seccomp=(the kit filter file){{else}} {{.}}{{end}}{{end}} ] capadd={{.HostConfig.CapAdd}} cgroupns={{.HostConfig.CgroupnsMode}}' "$ENGINE2" 2>&1
  local begin=$EPOCHREALTIME up=0 until=$(( $(date +%s) + 90 ))
  while (( $(date +%s) < until && $(date +%s) < BODY_END )); do
    if t 10 docker exec "$WORKER" docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then up=1; break; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$ENGINE2" 2>/dev/null)" = true ] || break
    sleep 0.5
  done
  local secs
  secs=$(awk -v a="$EPOCHREALTIME" -v b="$begin" 'BEGIN{printf "%.1f", a-b}')
  if [ $up = 1 ]; then
    echo "engine with limits up: yes, it answered on the socket after ${secs}s"
    t 30 docker exec "$WORKER" docker info --format '  nested engine: server={{.ServerVersion}} storage={{.Driver}} cgroupdriver={{.CgroupDriver}} secopts={{json .SecurityOptions}}' 2>&1
    echo "first nested container:"
    out=$(t 240 docker exec "$WORKER" docker run --rm "$ALPINE" sh -c 'id; echo nested-ok' 2>&1)
    echo "$out" | tail -3 | sed 's/^/  /'
    if echo "$out" | grep -q nested-ok; then return 0; fi
    echo "the first nested container did not run"
  else
    echo "engine with limits up: no, after ${secs}s (running=$(docker inspect -f '{{.State.Running}}' "$ENGINE2" 2>/dev/null), exit code=$(docker inspect -f '{{.State.ExitCode}}' "$ENGINE2" 2>/dev/null))"
  fi
  engine2_errors
  return 1
}

# engine2_processes: every process in the engine container's tree, as the machine's Docker sees it (--pid host),
# with a nested container running
engine2_processes() {
  t 120 docker exec "$WORKER" docker run -d --name kit-sleeper "$ALPINE" sleep 3003 >/dev/null 2>&1
  sleep 2
  local epid
  epid=$(docker inspect -f '{{.State.Pid}}' "$ENGINE2" 2>/dev/null)
  echo "every process in the engine container's tree, as the machine's Docker sees it (--pid host), a nested sleep 3003 running:"
  record container "$PIDS"
  t 60 docker run --rm --name "$PIDS" --label "$LABEL" --pid host --network none --entrypoint ps "$SELF" -eo uid=,pid=,ppid=,args= 2>&1 |
    awk -v root="$epid" '
      { uid[$2]=$1; ppid[$2]=$3; line=""; for (i=4;i<=NF;i++) line=line (i>4?" ":"") $i; cmd[$2]=line; order[n++]=$2 }
      END {
        printf "  %-8s %-8s %s\n", "UID", "PID", "COMMAND"; shown=0; zero=0
        for (k=0;k<n;k++) { p=order[k]; q=p; inside=0
          for (d=0; d<64 && q!="" && q!=0; d++) { if (q==root) { inside=1; break } q=ppid[q] }
          if (!inside) continue
          printf "  %-8s %-8s %s\n", uid[p], p, substr(cmd[p],1,140); shown++
          if (uid[p]==0) zero++
        }
        if (!shown) printf "  (no process found under the engine container, pid %s, among %d processes listed)\n", root, n
        else printf "processes in the tree: %d, of them with uid 0: %d\n", shown, zero
      }'
  t 60 docker exec "$WORKER" docker rm -f kit-sleeper >/dev/null 2>&1
}

limits_engine() {
  heading "7. The engine with limits"
  echo "machine's Docker: $(t 30 docker version --format 'server={{.Server.Version}} api={{.Server.APIVersion}}' 2>&1)"
  stop_engine
  echo "the engine of section 3 is stopped"
  local blog=/run/engine-trial-build.log blimit=600 bstart rc
  [ "${ENGINE_TRIAL_SELFTEST:-}" = build-slow ] && blimit=5
  bstart=$(date +%s)
  note "building the image of the engine with limits (a few minutes the first time; at most ${blimit}s)"
  t "$blimit" docker build --progress plain -t "$LIMITS_IMAGE" /kit/limits > "$blog" 2>&1; rc=$?
  if [ $rc != 0 ]; then
    if [ $rc = 124 ] || [ $rc = 137 ]; then
      echo "not tried: the build did not finish (time limit ${blimit}s, exit $rc); its last lines:"
    else
      echo "not tried: the build failed (exit $rc); its last lines:"
    fi
    tail -12 "$blog" | cut -c1-300 | sed 's/^/  /'
    return 0
  fi
  echo "image $LIMITS_IMAGE built in $(( $(date +%s) - bstart ))s"
  grep -E '^#[0-9]+ [0-9.]+ (Need to get|setuid files left)' "$blog" | sed -E 's/^#[0-9]+ [0-9.]+ //' | cut -c1-200 | sed 's/^/  /'

  state limits_engine no
  state limits "not tried"
  local extra up=0
  for extra in "" "--security-opt apparmor=unconfined" "--security-opt apparmor=rootlesskit"; do
    # shellcheck disable=SC2086
    try_engine2 $extra; rc=$?
    if [ $rc = 0 ]; then up=1; state limits_engine yes; echo "engine with limits: up with the extra options: ${extra:-none}"; break; fi
    if [ $rc = 2 ]; then echo "the AppArmor fallbacks are not tried: they cannot help when the option itself is refused"; break; fi
  done
  if [ $up = 0 ]; then echo; echo "the engine with limits did not come up; its checks are skipped"; return 0; fi

  echo
  t 30 docker exec "$WORKER" docker info --format 'nested engine: cgroup driver={{.CgroupDriver}} cgroup version={{.CgroupVersion}} memory limit={{.MemoryLimit}}' 2>&1
  local m oom next
  m=$(t 120 docker exec "$WORKER" docker run --rm -m 64m "$ALPINE" cat /sys/fs/cgroup/memory.max 2>&1 | tail -1)
  echo "nested docker run -m 64m sees memory.max = $m"
  echo "engine container on the machine's Docker before the allocation: $(docker inspect -f 'running={{.State.Running}} OOMKilled={{.State.OOMKilled}}' "$ENGINE2" 2>&1)"
  t 120 docker exec "$WORKER" docker run --name kit-oom -m 64m "$ALPINE" dd if=/dev/zero of=/dev/null bs=200M count=1 >/dev/null 2>&1
  oom=$(t 30 docker exec "$WORKER" docker inspect -f 'exit code={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' kit-oom 2>&1)
  echo "a 200 MB allocation (dd bs=200M) in a container with -m 64m: $oom"
  t 120 docker exec "$WORKER" docker run --name kit-next "$ALPINE" true >/dev/null 2>&1
  next=$(t 30 docker exec "$WORKER" docker inspect -f 'exit code={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' kit-next 2>&1)
  echo "the container started right after it: $next"
  t 60 docker exec "$WORKER" docker rm -f kit-oom kit-next >/dev/null 2>&1
  echo "engine container on the machine's Docker after the allocation: $(docker inspect -f 'running={{.State.Running}} OOMKilled={{.State.OOMKilled}}' "$ENGINE2" 2>&1)"
  if [ "$m" = 67108864 ] && echo "$oom" | grep -q 'OOMKilled=true'; then
    state limits applied; echo "limits: applied (memory.max is 64 MiB and the allocation was killed)"
  else
    state limits "not applied"; echo "limits: not applied"
  fi

  echo
  echo "-- feature battery against the engine with limits"
  local log=/run/engine-trial-battery2
  t 480 docker exec -i -e ALPINE="$ALPINE" -e BUSYBOX="$BUSYBOX" "$WORKER" bash -s < /kit/battery.sh 2>&1 | tee "$log"
  state battery2 "$(grep -c '^PASS ' "$log")/13"
  echo "battery against the engine with limits: $(grep -c '^PASS ' "$log") of 13 passed"

  echo
  engine2_processes
}

# ---------------------------------------------------------------- body, supervisor, clean-up

body() {
  facts
  if ! base; then state stopped "the base did not come up"; return; fi
  if engine; then
    battery
    processes
    limits
  fi
  limits_engine
}

cleanup() {
  heading "Clean-up"
  [ -s "$CREATED" ] || { echo "nothing was created"; return; }
  local pass kind name left
  local containers volumes networks
  containers=$(tac "$CREATED" | awk '$1=="container"{print $2}' | awk '!seen[$0]++')
  volumes=$(awk '$1=="volume"{print $2}' "$CREATED" | awk '!seen[$0]++')
  networks=$(tac "$CREATED" | awk '$1=="network"{print $2}' | awk '!seen[$0]++')
  for pass in 1 2 3; do
    for name in $containers; do
      tc 10 docker container inspect "$name" >/dev/null 2>&1 && tc 60 docker rm -f -v "$name" >/dev/null 2>&1
    done
    for name in $volumes; do
      tc 10 docker volume inspect "$name" >/dev/null 2>&1 && tc 30 docker volume rm "$name" >/dev/null 2>&1
    done
    for name in $networks; do
      tc 10 docker network inspect "$name" >/dev/null 2>&1 && tc 30 docker network rm "$name" >/dev/null 2>&1
    done
    sleep 1
    if (( CLEAN_END - $(date +%s) < 65 )); then left="(not checked: the kit's time limit is reached)"; break; fi
    left=$(leftovers)
    [ -z "$left" ] && break
  done
  echo "removed by name, each one this run created: $(echo $containers $volumes $networks)"
  if [ -n "$left" ]; then echo "objects named $P-... left (remove them by hand, see the README):"; echo "$left" | sed 's/^/  /'
  else echo "objects named $P-... left: none"; fi
}

result_line() {
  local engine=no battery=0/13 options="not reached" stopped="" lup="not tried" lim="not tried" battery2=0/13
  # shellcheck disable=SC1090
  [ -s "$STATE" ] && while IFS='=' read -r k v; do
    case $k in
      engine) engine=$v ;; battery) battery=$v ;; options) options=$v ;; stopped) stopped=$v ;;
      limits_engine) lup=$v ;; limits) lim=$v ;; battery2) battery2=$v ;;
    esac
  done < "$STATE"
  if [ -n "$stopped" ]; then
    echo "STOPPED: $stopped"
    [ -s /run/engine-trial-battery ] && [ "$battery" = 0/13 ] && battery="$(grep -c '^PASS ' /run/engine-trial-battery)/13"
    [ -s /run/engine-trial-battery2 ] && [ "$battery2" = 0/13 ] && battery2="$(grep -c '^PASS ' /run/engine-trial-battery2)/13"
  fi
  echo
  echo "RESULT: engine up=$engine battery=$battery options=$options limits-engine up=$lup limits=$lim battery2=$battery2"
}

kill_tree() {
  local pids=$1 all="" next p
  while [ -n "$pids" ]; do
    all="$all $pids"; next=""
    for p in $pids; do next="$next $(ps -o pid= --ppid "$p" 2>/dev/null)"; done
    pids=$(echo $next)
  done
  kill -KILL $all 2>/dev/null
}

finish() {
  local why=$1
  trap '' INT TERM USR1
  [ -n "$why" ] && { kill_tree "$BODY"; wait "$BODY" 2>/dev/null; state stopped "$why"; }
  kill "$WATCH" 2>/dev/null
  cleanup
  result_line
  note "done in $(( $(date +%s) - START ))s"
  exec 1>&-
  wait "$SANITIZER" 2>/dev/null
  exit 0
}

main() {
  exec 3>&1
  exec 1> >(tr -cd '\11\12\40-\176' >&3)
  SANITIZER=$!
  echo "ENGINE TRIAL KIT"
  note "started; the result goes to standard output"
  if ! refuse_if_leftovers; then exec 1>&-; wait "$SANITIZER" 2>/dev/null; exit 2; fi
  : > "$CREATED"; : > "$STATE"
  trap 'finish "interrupted"' INT
  trap 'finish "stopped by a signal"' TERM
  trap 'finish "the 25-minute time limit was reached"' USR1
  body &
  BODY=$!
  ( sleep "$WATCHDOG_AFTER"; kill -USR1 $$ ) >/dev/null 2>&1 &
  WATCH=$!
  wait "$BODY"
  finish ""
}

main "$@"
