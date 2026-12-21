# Engine trial kit

This kit checks whether a private, rootless Docker engine can run in a container of its own beside a hardened worker container on this computer's Docker Desktop. It runs by itself, writes one plain-text file, `result.txt`, and removes everything it created.

**Please send back `result.txt`.**

## What you need

- Docker Desktop, started, with Linux containers (the default).
- A terminal: PowerShell on Windows, Terminal on a Mac. Nothing else: no WSL distribution, no git, no bash.
- About 1.5 GB of free disk space, and about 4 GB of memory that Docker Desktop may use (Settings, Resources). The kit limits its two main containers to 2 GiB each.
- Docker Desktop's "Enhanced Container Isolation" switched off, if your Docker Desktop has it. It blocks the kit's access to Docker.

## Run it

Open the terminal in this folder (the one that holds this README and the `Dockerfile`) and type these two commands. They are the same on Windows and on a Mac:

```
docker build -t engine-trial-kit .
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock engine-trial-kit > result.txt
```

- The first command builds the kit's image, about one minute. The second runs the kit: usually two to five minutes, and never more than 15 minutes, because every step has a time limit.
- Together they download about 210 MB the first time: about 60 MB for the kit's image, about 130 MB for the Docker engine image and about 20 MB of small images and packages during the run.
- While it runs, short progress lines such as `[kit 12s] 3. The engine` appear in the terminal. The result goes only into `result.txt`. The last line of `result.txt` starts with `RESULT:`.
- The kit is given access to Docker (the `-v /var/run/docker.sock...` part) because it starts its test containers on your Docker. It creates only objects whose names start with `engine-trial-`, and removes exactly those at the end.

**About `> result.txt` in PowerShell.** Windows PowerShell 5.1 saves redirected output as UTF-16 text, PowerShell 7 as UTF-8. The kit writes only plain ASCII characters, so the content is the same either way and the file is fine to send as it is. This was not tested on Windows.

## If something goes wrong

- **To stop it**, press Ctrl+C once and wait. The kit removes what it created, writes what it found so far into `result.txt` and ends. Send that file back too. If the terminal returns at once and `docker ps` still lists a container made from `engine-trial-kit`, the kit is still running; it ends and cleans up by itself within 15 minutes of its start.
- **If it says "STOPPED: objects named engine-trial-... already exist"**, an earlier run did not finish. The message (in the terminal and in `result.txt`) lists the exact commands that remove them, for example `docker rm -f -v engine-trial-worker`. Run those, then run the kit again. The kit never removes objects it did not create in the same run.
- **If it says it cannot reach Docker**, start Docker Desktop and wait until it says it is running, then run the second command again.
- **If the first command fails**, send back the last 20 lines it printed instead.

## What it checks

`result.txt` has these sections:

1. **Facts.** Docker's version, and from Docker: the operating system, kernel version, processor architecture, security options, cgroup driver and version, storage driver, number of CPUs and memory. It never records the computer's name, a user name, a folder of the computer, or Docker's full system information.
2. **The base.** Two networks, one of them internal; a small web proxy as the only way out; a hardened worker container (user 1000, every capability dropped, no new privileges, Docker's default system-call filter, read-only root). It records the worker's capability lines, and that the worker reaches the web through the proxy and not without it. If the internal network's isolated gateway mode is refused, it uses a plain internal network and says so.
3. **The engine.** A rootless Docker engine in its own container that shares the worker's network, reached through a socket file in a shared volume. It starts with a minimal option set: a system-call filter (Docker's default plus `clone`, `unshare`, `setns`, `mount`, `umount2`, `pivot_root`, `sethostname`, `keyctl`), `/dev/net/tun`, and only the capabilities SETUID and SETGID. If the engine does not come up, the kit records its error lines and tries again with `--security-opt apparmor=unconfined`, then with `--security-opt apparmor=rootlesskit`.
4. **A feature battery**, run from the worker against that engine: published ports, read-only and read-write mounts of the workspace, `docker exec`, `docker build` with and without the proxy, and Docker Compose with a health check. Each step reads PASS or FAIL.
5. **Where nested processes run**: the user id and process id, as Docker Desktop's own Linux system sees them, of a container started as root and one started as user 1234 inside the engine, and of the engine's own processes.
6. **Limits and privileged mode**: whether a memory limit set inside the engine takes effect, and whether the engine accepts a container started with `--privileged`.
7. **One result line**: `RESULT: engine up=<yes|no> battery=<passed>/<total> options=<what was needed beyond the minimal set, or none>`.

The workspace and the socket are Docker volumes, not folders of your computer. Every image the kit uses is pinned to an exact version that exists for both Intel or AMD (amd64) and Apple Silicon or other ARM (arm64) processors.

## What it leaves behind, and how to remove it

The kit removes every container, network and volume it created. It leaves the images it built and downloaded, so that a second run is faster. To remove them afterwards, run:

```
docker image rm engine-trial-kit
docker image rm docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9
docker image rm docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439
```

If a command says the image is in use by another container, or does not exist, that image was not the kit's alone or was not downloaded; leave it. The build also leaves a few hundred megabytes of build cache, which Docker Desktop shows under Builds.

## For whoever maintains the kit

- `kit.sh` is the whole run; `battery.sh` is the feature battery it runs in the worker; `seccomp-minimal.json` is the engine's system-call filter. The kit's image also serves as the worker's and the proxy's image.
- Setting `ENGINE_TRIAL_SELFTEST=engine-fails` (`docker run -e ENGINE_TRIAL_SELFTEST=engine-fails ...`) gives the engine an unknown flag, so that every attempt fails. It exercises the fallback attempts, the "none came up" path and the clean-up after a failure.
- Setting `ENGINE_TRIAL_SELFTEST=short-limit` makes the time limit fire after 15 seconds, to exercise the stop and clean-up on the time limit.
- The kit has been run only on amd64 Linux with Docker Engine, not on Docker Desktop, Windows, a Mac or arm64.
