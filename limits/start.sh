#!/bin/sh
# Start step of the engine with limits. Runs as root of the engine container (docker run --user 0) for a moment only,
# with the capabilities SETUID and SETGID, then gives up root for good:
#  1. moves every process out of the cgroup-namespace root into /init.scope;
#  2. enables the controllers down to user.slice/user-1000.slice, the path rootless dockerd reads;
#  3. creates user@1000.service/init.scope, moves itself there and gives others (uid 1000) write on the delegation files;
#  4. starts systemd --user as uid 1000 in the background, moves itself back to /init.scope;
#  5. execs docker-init as uid 1000, so that PID 1 is not root and reaps the user manager.
set -eu
C=/sys/fs/cgroup
U=$C/user.slice/user-1000.slice/user@1000.service
echo "start: $(id) pid=$$ cgroup=$(cat /proc/self/cgroup)"
grep -E 'CapEff|CapBnd|NoNewPrivs' /proc/self/status | sed 's/^/start: /'
echo "start: cgroup mount: $(grep -E ' /sys/fs/cgroup ' /proc/self/mountinfo | cut -d' ' -f4-6,9-)"
echo "start: controllers at the namespace root: $(cat $C/cgroup.controllers)"
CTL=""
for c in cpu memory pids io cpuset; do
  if grep -qw "$c" $C/cgroup.controllers; then CTL="$CTL +$c"; fi
done
mkdir -p $C/init.scope $U/init.scope
for p in $(cat $C/cgroup.procs); do echo "$p" > $C/init.scope/cgroup.procs 2>/dev/null || true; done
echo "$CTL" > $C/cgroup.subtree_control
echo "$CTL" > $C/user.slice/cgroup.subtree_control
echo "$CTL" > $C/user.slice/user-1000.slice/cgroup.subtree_control
[ "$(stat -c %u /run/user/1000 2>/dev/null)" = 1000 ] || { mkdir -p -m 0700 /run/user/1000 && chown 1000:1000 /run/user/1000; }
mkdir -p /run/systemd/system
DROP="setpriv --reuid=1000 --regid=1000 --clear-groups --inh-caps=-all --ambient-caps=-all --"
ENV="env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/home/rootless USER=rootless LOGNAME=rootless SHELL=/bin/sh XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus container=docker"
# Move first, then open the files: root without CAP_DAC_OVERRIDE may write only files it owns and may write.
echo $$ > $U/init.scope/cgroup.procs
chmod o+w $U $U/cgroup.procs $U/cgroup.threads $U/cgroup.subtree_control $U/init.scope $U/init.scope/cgroup.procs $U/init.scope/cgroup.threads $U/init.scope/cgroup.subtree_control
$DROP $ENV /usr/lib/systemd/systemd --user &
echo $$ > $C/init.scope/cgroup.procs
echo "start: user manager $! in $(cat /proc/$!/cgroup); user-1000.slice controllers: $(cat $C/user.slice/user-1000.slice/cgroup.controllers)"
echo "start: giving up root: exec docker-init -- sleep infinity as uid 1000"
exec $DROP $ENV /usr/local/bin/docker-init -- sleep infinity
