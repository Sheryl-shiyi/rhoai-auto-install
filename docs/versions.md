# Versions

The pins in `values.yaml`, and why.

| Component | Pin | Approval | Why |
|---|---|---|---|
| RHOAI | `rhods-operator.3.5.4`, channel `stable-3.5` | **Manual** | the release rhoai-maas-guide is validated on |
| RHCL | `rhcl-operator.v1.4.4`, channel `stable-1.4` | **Manual** | `stable` heads at 1.4.3, whose wasm-shim holds responses open on upstream errors and compressed bodies. 1.5.0 is untested here |
| `AUTH_SERVICE_TIMEOUT` | `2s` | — | the 200ms default is too short (RHOAIENG-71638); rhoai-maas-guide suggests 10s, 2s is what maas-pulse runs and has tested |
| NVIDIA GPU Operator | channel `v26.3` | Automatic | runs the maas-pulse demo cluster; the guide still names v25.3 |
| cert-manager | channel `stable-v1` | Automatic | as in the guide |
| LeaderWorkerSet | channel `stable-v1.0` | Automatic | as in the guide |
| NFD | channel `stable` | Automatic | as in the guide |
| Cluster Observability Operator | channel `stable` | Automatic | as in the guide |
| MaaS Postgres | `registry.redhat.io/rhel9/postgresql-16@sha256:18c881e2…` | — | as in the guide: one pod, 20Gi |

**Manual approval has a side effect:** OLM holds every InstallPlan in a namespace that has one Manual
Subscription. RHCL lives in `openshift-operators`, so other operators there stop updating on their
own. install.sh approves only plans that hold RHCL's own operators (and, on OpenShift 4.20, the Service
Mesh plan the GatewayClass needs) and stops on any other mix.

**Matches rhoai-maas-guide commit `d2e6c3b` (2026-12-10).** Its tags are `rhoai3.5` and
`rhoai3.5.2`; its main branch is validated on 3.5.4.

## Tested

| Date | Cluster | Result |
|---|---|---|
| 2026-12-10 | OpenShift 4.21.42 on AWS us-east-2, fresh (cert-manager already installed by the provider: detected and left alone) | first install 6 min, `verify.sh` 23/23; re-run 1 min 40 s, 23/23, Postgres password kept; `/v1/models` 200 with a token; maas-api schema v5 in the `maas` database |
| 2026-12-10 | same cluster, after adding the Observe & monitor flag | re-run 25/25; then maas-pulse installed on top with its own `all-in-one.sh` (app only) |
| 2026-12-11 | OpenShift 4.21.45 on AWS us-east-2, fresh (RHDP, as above), both repos cloned fresh from GitHub | install 6 min 22 s, 25/25; maas-pulse 2 min; models Ready 27 min after scaling the GPUs; maas-pulse's verify-deployment 17/17 and its five demo scenes passed |
