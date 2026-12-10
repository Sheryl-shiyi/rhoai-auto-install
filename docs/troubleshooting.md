# Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `InsufficientInstanceCapacity` on GPU machines | AWS has no capacity for that type in the zone right now | Usually clears in minutes; the machine controller retries. If not: another size of the same GPU family, or a MachineSet in another zone that has a subnet |
| Kuadrant `Ready=False`, reason `MissingDependency` | Kuadrant started before Istio existed | `oc delete pod -n openshift-operators -l app=kuadrant,control-plane=controller-manager` (install.sh does this once) |
| Kuadrant `Ready=False`, `authorino-server-cert` not found | an RHCL upgrade recreated the Authorino Service without its serving-cert annotation | `oc annotate svc authorino-authorino-authorization -n kuadrant-system service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert --overwrite` |
| `install.sh` stops: RHOAI or RHCL "older than the pinned" | someone installed an older version before | Move that Subscription to the pinned channel and approve its upgrade, or remove it and re-run |
| DSCI stuck on "ClusterObservability operator must be installed" | RHOAI checked before COO finished | `oc annotate monitorings.services.platform.opendatahub.io default-monitoring rhoai-auto-install/reconcile="$(date +%s)" --overwrite` |
| Pods stay Pending after GPU nodes are Ready | the GPU operator has not labelled the nodes yet | wait a few minutes |
| `TooManyOperatorGroups` | two OperatorGroups in one namespace | install.sh only creates one where none exists; remove the extra one |
