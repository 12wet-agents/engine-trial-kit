# Engine trial kit

This kit checks whether a private, rootless Docker engine can run in a container of its own beside a hardened worker container on this computer's Docker Desktop, and then whether a second form of that engine, one that applies memory limits to the containers it starts, comes up there too. It runs by itself, writes one plain-text file, `result.txt`, and removes everything it created.

**Please send back `result.txt`.**

## What you need

- Docker Desktop, started, with Linux containers (the default).
- A terminal: PowerShell on Windows, Terminal on a Mac. Nothing else: no WSL distribution, no git, no bash.
- About 2.5 GB of free disk space, and about 4 GB of memory that Docker Desktop may use (Settings, Resources). The kit limits its two main containers to 2 GiB each.
- Docker Desktop's "Enhanced Container Isolation" switched off, if your Docker Desktop has it. It blocks the kit's access to Docker.

## Run it

Open the terminal in this folder (the one that holds this README and the `Dockerfile`) and type these two commands. They are the same on Windows and on a Mac:

```
docker build -t engine-trial-kit .
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock engine-trial-kit > result.txt
```

- The first command builds the kit's image, about one minute. The second runs the kit: usually five to ten minutes, and never more than 25 minutes, because every step has a time limit. The longest step is section 7, where the kit builds a second engine image on your Docker; that build has its own limit of 10 minutes, and if it does not finish the kit says so and goes on.
- Together they download about 265 MB the first time: about 60 MB for the kit's image, about 130 MB for the Docker engine image, about 20 MB of small images and packages during the run, and for section 7 about 30 MB for a Debian base image (from its manifest) and about 25 MB of Debian package lists and packages (measured on amd64).
- While it runs, short progress lines such as `[kit 12s] 3. The engine` appear in the terminal. The result goes only into `result.txt`. The last line of `result.txt` starts with `RESULT:`.
- The kit is given access to Docker (the `-v /var/run/docker.sock...` part) because it starts its test containers on your Docker. It creates only objects whose names start with `engine-trial-`, and removes exactly those at the end.

**About `> result.txt` in PowerShell.** Windows PowerShell 5.1 saves redirected output as UTF-16 text, PowerShell 7 as UTF-8. The kit writes only plain ASCII characters, so the content is the same either way and the file is fine to send as it is. This was not tested on Windows.

## If something goes wrong

- **To stop it**, press Ctrl+C once and wait. The kit removes what it created, writes what it found so far into `result.txt` and ends. Send that file back too. If the terminal returns at once and `docker ps` still lists a container made from `engine-trial-kit`, the kit is still running; it ends and cleans up by itself within 25 minutes of its start.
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
7. **The engine with limits.** The kit builds a second engine image from the files in `limits/` (Debian, the user-level systemd, Docker's rootless programs), stops the engine of section 3 and starts the second one beside the same worker. It adds two options to the minimal set: `--user 0`, because a start step runs as root for a moment, hands a part of the container's cgroup tree to user 1000 and then gives up root for good; and `--security-opt writable-cgroups=true`. It records the Docker version, whether `writable-cgroups` was accepted (or the exact refusal), whether the engine came up and after how many seconds, and its error lines if not, trying `apparmor=unconfined` and then `apparmor=rootlesskit` as in section 3. When it is up: the nested engine's cgroup driver; the `memory.max` a `docker run -m 64m` sees; a 200 MB allocation in a 64 MB container, with its exit code and whether it was killed for lack of memory (`OOMKilled`); the same flag for a container started right after; the feature battery once more; and the user id of every process of the engine container, as your Docker sees them, which should show no user 0 after the start step. "Limits applied" means `memory.max` reads 67108864 and the allocation was killed. This section runs even when the engine of section 3 did not come up.
8. **One result line**: `RESULT: engine up=<yes|no> battery=<passed>/13 options=<what section 3 needed beyond the minimal set, or none> limits-engine up=<yes|no|not tried> limits=<applied|not applied|not tried> battery2=<passed>/13`.

The workspace and the socket are Docker volumes, not folders of your computer. Every image the kit uses is pinned to an exact version that exists for both Intel or AMD (amd64) and Apple Silicon or other ARM (arm64) processors.

## What it leaves behind, and how to remove it

The kit removes every container, network and volume it created. It leaves the images it built and downloaded, so that a second run is faster. To remove them afterwards, run:

```
docker image rm engine-trial-kit
docker image rm engine-trial-limits
docker image rm debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
docker image rm docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9
docker image rm docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439
```

If a command says the image is in use by another container, or does not exist, that image was not the kit's alone or was not kept as an image of its own by your Docker; leave it. The two builds also leave a few hundred megabytes of build cache, which Docker Desktop shows under Builds.

## For whoever maintains the kit

- `kit.sh` is the whole run; `battery.sh` is the feature battery it runs in the worker; `seccomp-minimal.json` is the engine's system-call filter. The kit's image also serves as the worker's and the proxy's image.
- `limits/` holds the second engine's image: `Dockerfile`, the start step `start.sh`, the user unit `docker.service` and `dockerd.env` (the proxy for nested pulls). Both of its base images are pinned by the digest of a multi-platform index; the Debian packages come from Debian's current archive and are not pinned.
- Setting `ENGINE_TRIAL_SELFTEST=engine-fails` (`docker run -e ENGINE_TRIAL_SELFTEST=engine-fails ...`) gives the engine of section 3 an unknown flag and makes the start step of the engine with limits fail, so that every attempt fails. It exercises the fallback attempts, the "none came up" paths and the clean-up after a failure.
- Setting `ENGINE_TRIAL_SELFTEST=build-slow` gives the build of section 7 a limit of 5 seconds, to exercise "the build did not finish".
- Setting `ENGINE_TRIAL_SELFTEST=short-limit` makes the time limit fire after 15 seconds, to exercise the stop and clean-up on the time limit.
- This version has been run on amd64 Linux only: with Docker Engine 29.9.2 and 28.0.4 (Ubuntu 24.04, where AppArmor made both engines need `apparmor=rootlesskit`), and under Docker Desktop for Linux 4.103.0, where both came up as they are. It has not been run on Windows, a Mac or arm64.
