# rhoai-auto-install

Install **Red Hat OpenShift AI** on a clean OpenShift cluster with one command: the operators,
the DataScienceCluster, the **Models-as-a-Service** platform, a **GPU** layer on AWS, and
monitoring. Applications go on top. [maas-pulse](https://github.com/Sheryl-shiyi/maas-pulse) is
the first one.

```bash
oc login --server=https://api.<cluster>:6443 ...
./install.sh            # about 6 minutes on a fresh OpenShift 4.21 cluster; a re-run under 2
./verify.sh             # read-only checks, any time
```

## What it installs

| Layer | What | Switch |
|---|---|---|
| Operators | RHOAI (pinned), cert-manager, LeaderWorkerSet | always |
| Platform | DSCInitialization, DataScienceCluster: dashboard, kserve, model registry, AI pipelines, workbenches | `components.*` |
| **MaaS** | Red Hat Connectivity Link 1.4.4 (Kuadrant, Authorino with TLS and 3 replicas), the `maas-default-gateway` (2Gi proxy), Postgres, `aigateway.modelsAsAService`, maas-api, dashboard pages (Gen AI Studio, Models-as-a-Service, Observe & monitor) | `maas.enabled` (on) |
| **GPU** | Node Feature Discovery, NVIDIA GPU Operator and ClusterPolicy, GPU MachineSets (L40S, A10G) with the `nvidia.com/gpu:NoSchedule` taint, **created at 0 replicas** | `gpu.enabled` (on) |
| Monitoring | user-workload monitoring, Cluster Observability Operator, DSCI metrics (90 days) | `monitoring.enabled` (on) |

Everything is set in one file, [`values.yaml`](values.yaml). Change it with `-f my-values.yaml` (a
partial file is enough: it is layered on top of values.yaml, and `-f` can repeat) or `--set key=value`:

```bash
./install.sh --set gpu.enabled=false                    # no GPU layer
./install.sh --set maas.enabled=false                   # RHOAI without MaaS
./install.sh --set gpu.replicas=1                       # first install only: start the GPU nodes at once
```

## Requirements

- OpenShift **4.20 or later**, logged in as **cluster-admin**.
- A default StorageClass (the MaaS Postgres needs a volume).
- For the GPU MachineSets: an **AWS** cluster. On other platforms the GPU operators are still
  installed, but you add GPU nodes yourself.
- On your machine: `oc`, `helm` 3 (Helm 4 is not tested), `python3` and `curl`. Works with macOS's own
  bash 3.2.

## How the test clusters were provisioned

Every test run so far used a cluster from the **Red Hat Demo Platform** (RHDP, open to Red Hat
associates and partners), catalog item **"OpenShift Container Platform Cluster (Multi-Cloud)"**:

| Option | Chosen | Not tested yet |
|---|---|---|
| Cloud provider | **AWS** (us-east-2); takes about an hour to deploy | CNV (OpenShift Virtualization): cheaper and faster, but no AWS, so no GPU MachineSets |
| Cluster size | **Multi-node**: 3 control-plane nodes that also run workloads, plus 2 workers (m5a.4xlarge) | Single Node OpenShift |
| OpenShift version | **4.21** (4.21.42 and 4.21.45) | 4.20, the catalog default and this repo's minimum |

Apart from the cluster itself, such a cluster comes with authentication through Red Hat build of
Keycloak (a `Keycloak` in namespace `keycloak` runs the console login), ingress certificates from
cert-manager, and optionally OpenShift Lightspeed. `install.sh` finds cert-manager and leaves it
alone; maas-pulse imports its OIDC demo realm into that Keycloak. The optional "Open Environment"
AWS credentials are not needed: the GPU MachineSets go through the cluster's own machine API.

Any other self-managed (installer-provisioned) OpenShift 4.20+ cluster on AWS should work the same
way. Not ROSA (no MachineSets to clone), and not a cluster without a cloud LoadBalancer: the MaaS
Gateway needs one. Each run's results are in
[docs/versions.md](docs/versions.md#tested).

## How it works

`install.sh` runs eight steps, each waiting for the one before. The order comes from
rhoai-maas-guide, where each step depends on the last:

1. **Preflight**: tools, cluster-admin, OpenShift version, default StorageClass. Detects the apps
   domain and ingress certificate, and leaves alone any operator someone else already installed
   (after checking that RHOAI and RHCL are not older than the pins).
2. **Operators**: namespaces and OperatorGroups (only where missing), then Subscriptions (Helm
   release `rhoai-operators`). RHOAI and RHCL use **Manual** approval, and the script approves only
   the InstallPlan for the pinned version, so nothing upgrades behind your back.
3. **Platform configuration**: user-workload monitoring (merged into an existing config), the
   LeaderWorkerSet instance, Kuadrant and the `openshift-default` GatewayClass.
4. **MaaS platform**: Authorino's TLS listener, serving certificate and replicas; the Gateway; Postgres
   and its connection Secret.
5. **DataScienceCluster**: the RHOAI operator's `default-dsci` is handed to Helm, then the DSC.
6. **MaaS API**: waits for maas-api and turns on the dashboard's Gen AI Studio and MaaS pages.
7. **GPU layer**: NFD and the ClusterPolicy, then `scripts/gpu-machinesets.py` clones the
   installer's worker MachineSet into the GPU MachineSets.
8. **Verify**: `verify.sh`.

It is safe to run again: existing namespaces, OperatorGroups and MachineSets are kept, and the
Helm releases (in namespace `rhoai-auto-install`) are upgraded. On a cluster that is not clean, it
stops before changing anything if a DataScienceCluster, the MaaS Gateway or its Postgres already
exist without having come from this installer. Operators someone else installed are left alone, so
are their instances (LeaderWorkerSet, Kuadrant, NFD, the GPU ClusterPolicy), and a custom CA bundle
in an existing DSCInitialization is kept.

The `maas`, `gpu` and `monitoring` switches are install-time choices: turning `maas` off later
removes the Kuadrant CR and the DSC's MaaS component, but leaves the Gateway, Postgres and RHCL.

## For apps on top: the platform contract

An app can rely on this:

- RHOAI at the version in [docs/versions.md](docs/versions.md), with MaaS through `aigateway`
  (an `AITenant` on `maas-default-gateway`), maas-api and its database.
- RHCL ≥ 1.4.4 with `AUTH_SERVICE_TIMEOUT=2s`, Authorino with TLS and 3 replicas.
- `maas-default-gateway` in `openshift-ingress` at `https://maas.<apps domain>`. As in
  rhoai-maas-guide it also answers on plain HTTP (port 80): send credentials to `https://` only. **A namespace attaches
  routes by carrying the label `maas.opendatahub.io/gateway-access=true`**, so apps never edit the
  Gateway.
- User-workload monitoring, so app ServiceMonitors and PodMonitors are scraped.
- GPU nodes tainted `nvidia.com/gpu:NoSchedule` and labelled by the GPU operator's feature
  discovery (`nvidia.com/gpu.product`), once the GPU MachineSets are scaled up.

Apps must not create these platform objects themselves: the operators, the DSC/DSCI, Kuadrant,
the Gateway.

## GPU nodes

The GPU MachineSets are created at 0 replicas, so nothing is billed until you scale them:

```bash
oc get machinesets -n openshift-machine-api | grep gpu
oc scale machineset <infra>-gpu-a10g-<zone> -n openshift-machine-api --replicas=2
oc scale machineset <infra>-gpu-l40s-<zone> -n openshift-machine-api --replicas=1
```

New nodes take about 10 minutes, plus a few more for the GPU operator to label them. AWS sometimes
reports `InsufficientInstanceCapacity` for a while; the machine controller keeps retrying.

## Versions and upgrades

Versions follow [rhoai-maas-guide](https://github.com/rh-aiservices-bu/rhoai-maas-guide): we use
the RHOAI release it is validated on. [docs/versions.md](docs/versions.md) lists the current pins
and the guide commit they match. [docs/upgrade.md](docs/upgrade.md) explains how to move to the
next release.

## Troubleshooting

See [docs/troubleshooting.md](docs/troubleshooting.md).

## Credits

Parts of this repository are adapted from
[rhoai-maas-guide](https://github.com/rh-aiservices-bu/rhoai-maas-guide) (Apache-2.0); see
[NOTICE](NOTICE). This repository is licensed under the Apache License 2.0.
