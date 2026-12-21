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

# Every image is pinned by the digest of a multi-platform index that lists linux/amd64 and linux/arm64.
ENGINE_IMAGE='docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9'
ALPINE='alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2'
BUSYBOX='busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028'

# The minimal option set of the engine container. The filter file is read by the docker command in this container.
MINIMAL=(--security-opt seccomp=/kit/seccomp-minimal.json --security-opt systempaths=unconfined
  --device /dev/net/tun --cap-drop ALL --cap-add SETUID --cap-add SETGID)
PROXY_ENV=(-e HTTP_PROXY=http://proxy:8888 -e HTTPS_PROXY=http://proxy:8888 -e NO_PROXY=localhost,127.0.0.1
  -e http_proxy=http://proxy:8888 -e https_proxy=http://proxy:8888 -e no_proxy=localhost,127.0.0.1)

CREATED=/run/engine-trial-created   # one line per object: <kind> <name>, written before the object is created
STATE=/run/engine-trial-state       # results the RESULT line is built from
START=$(date +%s)
BODY_END=$((START + 780))           # the steps stop after 13 minutes
WATCHDOG_AFTER=795                  # then the clean-up runs, each command limited, within the 15 minutes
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

# tc <seconds> <command...>: the same for the clean-up, which ends within the 15 minutes.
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
  echo "the engine did not come up with any of the three option sets; the later steps are skipped"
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

# ---------------------------------------------------------------- body, supervisor, clean-up

body() {
  facts
  if ! base; then state stopped "the base did not come up"; return; fi
  if ! engine; then return; fi
  battery
  processes
  limits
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
  local engine=no battery=0/13 options="not reached" stopped=""
  # shellcheck disable=SC1090
  [ -s "$STATE" ] && while IFS='=' read -r k v; do
    case $k in engine) engine=$v ;; battery) battery=$v ;; options) options=$v ;; stopped) stopped=$v ;; esac
  done < "$STATE"
  if [ -n "$stopped" ]; then
    echo "STOPPED: $stopped"
    [ -s /run/engine-trial-battery ] && [ "$battery" = 0/13 ] && battery="$(grep -c '^PASS ' /run/engine-trial-battery)/13"
  fi
  echo
  echo "RESULT: engine up=$engine battery=$battery options=$options"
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
  trap 'finish "the 15-minute time limit was reached"' USR1
  body &
  BODY=$!
  ( sleep "$WATCHDOG_AFTER"; kill -USR1 $$ ) >/dev/null 2>&1 &
  WATCH=$!
  wait "$BODY"
  finish ""
}

main "$@"
