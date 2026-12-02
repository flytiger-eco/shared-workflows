# Cluster Task

A GitHub composite action that submits and manages framework-agnostic distributed jobs
(from a single card up to multi-node, multi-card) on a Kubernetes PPU cluster.

The action runs on a CPU-only orchestration runner and consumes no accelerator itself.
All PPU resources are requested by the worker pods it creates.

## Features

- Declarative inputs: node count, cards per node, image and command.
- Gang scheduling through `PodGroup` with a dedicated `ppu-scheduler` and
  multi-node pod anti-affinity.
- Standard distributed environment contract injected into every worker pod.
- Automatic source staging: `$GITHUB_WORKSPACE` (plus optional artifacts) is packed and
  extracted inside the worker pod.
- Default CPU/memory limits derived from board type and card count.
- Separate scheduling and workload-log steps: the first waits for every pod to be scheduled; the second reports image pull/startup and streams worker-0 logs from the beginning until completion. By default both share the `timeout_minutes` budget. With `timeout_scope: execution`, queueing does not consume that budget: it starts at the first worker scheduling timestamp, including subsequent image startup and initialization. Cleanup runs on failure or cancellation.
- One-line `PPU usage` notice on the run page plus a collapsed usage summary in the job log, covering queue time and occupied/execution PPU card-hours; the GitHub Job Summary is left untouched.
- One `PPU queue` annotation emitted after the job ends, listing each pod's queue time (creation until scheduling). It is a warning with the latest scheduling failure reason when any pod queued for five minutes or more or never scheduled, and a notice otherwise. Apart from these two and errors, the action creates no run annotations.
- Logs of failed workers are shown, one group per pod, before cleanup removes them; log reads are time-limited and a read error never overrides the job result.
- Optional kernel log (`dmesg`) collection from worker nodes.

## Usage

```yaml
jobs:
  train:
    runs-on: <cpu-orchestration-runner-label>
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false

      - uses: flytiger-eco/shared-workflows/cluster-task@main
        with:
          image: <registry>/<image>:<tag>
          nnodes: 2
          nproc_per_node: 8
          node_selector: board-type=ZW-M890P
          timeout_minutes: 120
          command: |
            torchrun \
              --nnodes=$NNODES --nproc_per_node=$NPROC_PER_NODE \
              --node_rank=$NODE_RANK \
              --master_addr=$MASTER_ADDR --master_port=$MASTER_PORT \
              train.py
```

### Execution modes

| `nnodes` | Mode | Behavior |
|----------|------|----------|
| `0` (default) | Single pod | One pod, no `PodGroup` or headless `Service` |
| `1..N` | Gang | `N` worker pods, a `PodGroup` (`minMember=N`) and a headless `Service` for rendezvous |

### Launch modes

`launch_mode` selects where commands run and is independent of the pod allocation.
With the default `each-node`, behavior is unchanged: every pod runs `setup_command`
and then `command`. With `master` and two or more nodes, every pod first installs
SSH and joins a trusted passwordless mesh, then runs `setup_command`; only worker-0
runs the foreground `command`, while the other workers keep supervised SSH services
until cleanup. MPI is just one launcher that can be used in this mode.

### SSH installation

In multi-node master mode, each root container gets `openssh-server`, the SSH
client, `jq` and the packages they depend on. Suitable existing tools are kept;
otherwise authenticated packages are taken from `/mnt/wl_nas/devops/cache/openssh`
or downloaded from Aliyun mirrors and added to that cache. The image's global
APT/YUM repository configuration stays untouched.

| Image OS | Package path |
| --- | --- |
| Ubuntu 20.04/22.04/24.04; Debian 11/12/13 | APT with authenticated distribution metadata |
| CentOS Linux 7 (x86_64) | YUM with signed RPMs |
| CentOS Linux 8; CentOS Stream 8/9 (x86_64/aarch64) | DNF with signed RPMs |
| Alibaba Cloud Linux 2/3 (x86_64/aarch64) | YUM/DNF with signed RPMs |

End-of-life CentOS releases are served from the matching Aliyun archive, which
does not imply continued security updates. On CentOS 7 and Alibaba Cloud Linux 2,
`jq` comes from signed EPEL 7 packages. RPM signing keys are pinned to the vendor
identities; checksums or keys found on NAS are never trusted on their own.

Images need a writable root filesystem, Bash, their package manager, GNU timeout
and checksum tools, and a working TLS trust store; RPM images also need signature
verification and key download tools. MPI, PCCL, the accelerator SDK and other
frameworks must still come from the image or `setup_command`. SSH installation
does not enable privileged mode, build from source or fall back to other mirrors.
Master mode also needs Secret permissions in the namespace and a NAS runtime root
owned by the runner, both provisioned by cluster operators.

### Source staging

Git configuration files are excluded from the source archive, including repository,
submodule and worktree configs that may contain checkout credentials. Git objects,
refs and `HEAD` remain available for version metadata such as `git describe --always`.
The original workspace configuration is not changed. Set any custom Git configuration
on the worker instead. Use `persist-credentials: false` with checkout as shown above.

Additional artifacts are copied by basename when that name is not already present in
the workspace. Existing destinations are left unchanged, and missing paths are skipped
with a warning.

With `timeout_scope: execution`, set the caller job timeout high enough for queueing. GitHub job limits and cancellation still apply; this action cannot override them. API calls remain individually bounded, and an allocated worker cannot remain past its execution budget even if another worker is still waiting.

## Inputs

| Name | Required | Default | Description |
|------|----------|---------|-------------|
| `image` | yes | | Container image with job code and dependencies |
| `command` | yes | | Foreground shell command (`/bin/bash -c`), run on every pod or only on worker-0 depending on `launch_mode` |
| `launch_mode` | no | `each-node` | `each-node` or `master` |
| `setup_command` | no | | Per-pod initialization; in multi-node master mode it runs after the SSH mesh is ready and its exported variables are kept |
| `ssh_port` | no | `2222` | Preferred SSH port; when it is taken, each node picks a free alternative |
| `nnodes` | no | `0` | `0` selects one standalone pod; positive values set the gang worker count |
| `nproc_per_node` | no | `1` | PPU cards requested per pod (`alibabacloud.com/ppu`) |
| `namespace` | no | `default` | Kubernetes namespace |
| `timeout_minutes` | no | `60` | Budget for the selected scope; expiry reports `timeout` and triggers cleanup |
| `timeout_scope` | no | `overall` | `overall` includes queueing; `execution` allows unbounded queueing and starts the budget at the first worker allocation (each-node or single-pod mode). Multi-node master mode currently requires `overall`. |
| `host_volumes` | no | | `/host/a:/ctr/a,/host/b:/ctr/b`; NAS mounts are added by default |
| `extra_env` | no | | `KEY1=VAL1,KEY2=VAL2` |
| `master_port` | no | `29500` | Rendezvous port |
| `cleanup_policy` | no | `always` | Compatibility input, ignored; all resources are always cleaned up |
| `source_dir` | no | `/workspace/source` | Path where staged source is extracted in the pod |
| `node_selector` | no | | `KEY1=VAL1,...`, merged into `spec.nodeSelector` |
| `rack_policy` | no | | `same` for one automatically selected ICN rack, `spread` for balanced multi-rack placement; empty imposes no rack constraint |
| `rack_count` | no | | Exact rack count with `spread`, between 2 and `nnodes`; empty uses all eligible racks |
| `container_options` | no | | YAML snippet, see below |
| `artifact_paths` | no | | Extra paths (one per line) staged with the source |
| `job_suffix` | no | | Readable segment of resource names; a unique hash is always appended |
| `dmesg_policy` | no | `never` | `never` disables collection; `on_failure` and `always` both collect, print and retain logs on NAS |

`cleanup_policy` does not retain resources: cleanup always runs after success, failure,
timeout or cancellation. Currently `on_failure` and `always` have identical dmesg
behavior for every outcome, including successful jobs; neither limits NAS retention
to failed runs.

### `rack_policy` and `rack_count`

Choose ICN rack placement without naming racks:

| Policy | Placement |
| --- | --- |
| Empty (default) | No rack constraint; existing node selectors still apply |
| `same` | All workers share one automatically selected rack |
| `spread` | Workers span at least two matching racks, per-rack counts differ by at most one |

```yaml
nnodes: 8
nproc_per_node: 1
node_selector: "board-type=ZW-M890P,nic-type=cx8"
rack_policy: spread
rack_count: 4   # four racks, two workers each; use 2 for four workers each
```

An active policy requires `board-type=ZW-M890P` in `node_selector` and nodes carrying
an `icn-rack` label; `spread` requires `nnodes >= 2`. A simultaneous explicit
`icn-rack` node selector is rejected; 810E boards have no rack labels and reject
either policy. `rack_count` is only valid with `spread` and must be an integer
between 2 and `nnodes`; counts that do not divide evenly differ by at most one
(e.g. five workers across two racks use 3+2).

`same` anchors placement on the first assumed worker and does not backtrack the
whole gang to another rack when the chosen rack lacks capacity. `spread` uses
`maxSkew=1`, `minDomains=2` (or `rack_count`), `DoNotSchedule`, honoring node
affinity and taints. With `rack_count`, the action selects that many candidate
racks by node selectors, readiness, cordon, blocking taints and registered PPU
capacity; the candidate snapshot is not a reservation. Incompatible placement
waits within `timeout_minutes` and is never silently relaxed. Gang scheduling is
not transactional resource reservation.

The `task_racks` output reports a JSON array of `icn-rack` values per worker in
rank order (empty unless `rack_policy` is set), captured before cleanup; scheduling
logs also print each pod's node and rack.

### `container_options`

| Key | Maps to |
|-----|---------|
| `privileged` | container `securityContext.privileged` |
| `host_ipc` | pod `spec.hostIPC` |
| `host_network` | pod `spec.hostNetwork` (sets `dnsPolicy: ClusterFirstWithHostNet`) |
| `dns_policy` | pod `spec.dnsPolicy` |
| `shm_size` | `/dev/shm` emptyDir `sizeLimit` (default `64Gi`) |
| `cap_add` | `securityContext.capabilities.add`, comma separated |
| `cpus` / `cpu` | `resources.limits.cpu` |
| `memory` | `resources.limits.memory`; docker units `b/k/m/g/t` are converted |

When `cpus` or `memory` is not set, limits are computed per card and then capped:
`ZW-M890P` uses 31 cores and 256Gi (memory capped at 2048Gi), while `OAM-810E`
(including `ZW-810E`) uses 11 cores and 112Gi, with memory capped at
`min(cards * 112, 1600)Gi`. The 1600Gi cap stays below the ~1743Gi allocatable on
the smallest 810E node (kubelet system-reserved), so a 16-card whole-node job no
longer requests more memory than fits and deadlock gang scheduling; partial-node
jobs (<=14 cards) are unchanged. To request more, set `container_options.memory`
explicitly — the cap only applies to the auto-computed default.
Without a `board-type` selector, `OAM-810E` values are used.
The requested `board-type` value is preserved in the pod's node selector.

## Environment contract

Each worker pod receives:

| Variable | Value |
|----------|-------|
| `NNODES` / `WORLD_SIZE` | Number of worker pods |
| `NPROC_PER_NODE` | Cards per pod |
| `NODE_RANK` / `RANK` | Pod index |
| `LOCAL_RANK` | `0` |
| `MASTER_ADDR` | `127.0.0.1` in single-pod mode; worker-0 DNS via the headless `Service` in gang mode |
| `MASTER_PORT` | `master_port` input |
| `NODE_NAME` | Kubernetes node name |
| `SOURCE_DIR` | Source extraction directory |
| `CLUSTER_HOSTS_FILE` | Multi-node master: local ordered FQDN list |
| `CLUSTER_NODES_FILE` | Multi-node master: local node metadata with actual SSH ports |

In master mode, `cluster-ssh` and `cluster-exec` connect to each node on its actual
SSH port with strict host-key checking. A target may be the trusted FQDN, a pod or
host IP that maps to one node, or a short hostname (first DNS label) that matches
exactly one node; the connection always goes to the mapped FQDN and rank host key.
Remote commands load the target node's exported environment. `RANK` and
`WORLD_SIZE` describe nodes, not MPI processes. The command on worker-0 must wait
for its remote tasks and return their failures. The command's completion time is
recorded separately from container shutdown; at most ten seconds past the deadline
are used to report the result and stop SSH services, never to run the command longer.

Variables declared in the workflow or job `env` context are forwarded automatically.

## Outputs

| Name | Description |
|------|-------------|
| `job_name` | Resource name of the job |
| `job_status` | `succeeded`, `failed`, `timeout`, `cancelled` |
| `duration_seconds` | Job duration |
| `queue_duration_seconds` | Time until all PPU pods are scheduled |
| `occupied_ppu_card_hours` | PPU card-hours from pod scheduling until completion, including image pulling and startup |
| `execution_ppu_card_hours` | PPU card-hours while worker containers are running |
| `task_pods` | Comma-separated worker pod names |
| `task_racks` | JSON array of `icn-rack` values per worker in rank order; empty unless `rack_policy` is set |

The queue duration is measured from the first pod creation until every pod is scheduled. For a pod
that never schedules, it is measured until the job ends. Both card-hours metrics sum each
pod independently, so multi-node jobs are accounted for correctly.

## Action layout

```
action.yml          Composite action definition
scripts/            Naming, submission, monitoring, cleanup, SSH and dmesg scripts
tests/              Lifecycle, staging, master runtime and SSH installer tests
```
