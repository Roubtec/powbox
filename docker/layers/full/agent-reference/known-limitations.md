### `docker` is a Podman shim

- **What:** `docker` in this image is a shim that runs rootless `podman`. There is no Docker daemon and none can be started, so behaviour specific to Docker Engine, such as `docker buildx bake` or the daemon's own networking, cannot be measured in the container.
- **Why accepted:** by design: nested containers run rootless, with no privileged daemon and no host Docker socket. Behaviour that depends on Docker Engine is verified in CI or on the host.
- **Reopen if:** a task needs Docker Engine behaviour that neither CI nor the host can check.

### Nested containers do not inherit the caller's CPU affinity

- **What:** a container started with `docker run` or `podman run` does not inherit the CPU affinity of the process that started it, so `taskset` around the command does not confine the container's workload.
- **Why accepted:** by design of the container runtime, observed and carried. The runtime's resource flags (`--cpus`, `--cpuset-cpus`) are unlikely to help either: rootless Podman on `cgroupfs` gets no cgroup of its own in this container (see the powbox repository's `docs/rootless-podman.md`), so a nested workload is limited from inside, with the tool's own parallelism setting or a `taskset` that is part of the container's command.
- **Reopen if:** the agent container gains cgroup delegation, or a workload cannot be limited from inside.

### An unscoped `pg-dev-up up` assumes one caller at a time

- **What:** an unscoped `pg-dev-up up` takes no lock. When two of them run at the same moment, the one that loses the race can fail with a misleading message, such as one about a durable cluster. In a narrow window it can also discard the freshly created, still-empty cluster the other one is starting.
- **Why accepted:** by design. The unscoped cluster is one shared default, and parallel callers are meant to use `--worktree` or `--profile <id>`, which take a lock. The race was there before `pg-dev-up` learned to recover a cluster, and no data that matters is at risk.
- **Reopen if:** parallel callers turn out to need the unscoped default, or the race loses a cluster that held data.
