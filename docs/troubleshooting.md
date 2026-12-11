# Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `InsufficientInstanceCapacity` on GPU machines | AWS has no capacity for that type in the zone right now | Usually clears in minutes; the machine controller retries. If not: another size of the same GPU family, or a MachineSet in another zone that has a subnet |
| Kuadrant `Ready=False`, reason `MissingDependency` | Kuadrant started before Istio existed | `oc delete pod -n openshift-operators -l app=kuadrant,control-plane=controller-manager` (install.sh does this once) |
| Kuadrant `Ready=False`, `authorino-server-cert` not found | an RHCL upgrade recreated the Authorino Service without its serving-cert annotation | `oc annotate svc authorino-authorino-authorization -n kuadrant-system service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert --overwrite` |
| `install.sh` stops: RHOAI or RHCL "older than the pinned" | someone installed an older version before | Move that Subscription to the pinned channel and approve its upgrade InstallPlan, then re-run |
| `install.sh` stops: "the cluster already has objects this installer would create" | a DataScienceCluster, the MaaS Gateway or its Postgres was set up another way | Use a clean cluster, or remove the objects it lists. It checks before changing anything |
| "OLM offers X for rhods-operator, not the pinned Y" | the channel's upgrade graph goes to a different version than the pin | Pin X in your values (and check rhoai-maas-guide supports it), or approve that InstallPlan yourself |
| "InstallPlan … would also install …" | RHCL's Manual approval makes OLM hold every InstallPlan in `openshift-operators`, so another operator's upgrade rides in the same plan | Look at the plan; approve it yourself if the other upgrade is fine (`oc patch installplan <name> -n openshift-operators --type merge -p '{"spec":{"approved":true}}'`), then re-run |
| Helm: "another operation (install/upgrade/rollback) is in progress" | an earlier run was interrupted during a Helm call | `helm history <release> -n rhoai-auto-install`, then `helm rollback <release> -n rhoai-auto-install`, and re-run |
| "this installer is tested with Helm 3" | Homebrew's `helm` is Helm 4 now | Install Helm 3, or set `ALLOW_HELM4=true` to try Helm 4 |
| DSCI stuck on "ClusterObservability operator must be installed" | RHOAI checked before COO finished | `oc annotate monitorings.services.platform.opendatahub.io default-monitoring rhoai-auto-install/reconcile="$(date +%s)" --overwrite` |
| Pods stay Pending after GPU nodes are Ready | the GPU operator has not labelled the nodes yet | wait a few minutes |
| `TooManyOperatorGroups` | two OperatorGroups in one namespace | install.sh only creates one where none exists; remove the extra one |
