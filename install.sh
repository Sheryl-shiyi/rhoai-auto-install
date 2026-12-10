#!/usr/bin/env bash
# rhoai-auto-install: install the Red Hat OpenShift AI platform on a clean OpenShift cluster.
#
#   ./install.sh                     everything values.yaml enables
#   ./install.sh -f my-values.yaml   another values file
#   ./install.sh --set gpu.enabled=false
#
# The order follows rhoai-maas-guide's setup-maas.sh (operators, platform config, MaaS
# database, DataScienceCluster); each step waits for the last. Safe to re-run: existing
# namespaces, OperatorGroups and GPU MachineSets are kept, the Helm releases are upgraded.
# Needs: oc (logged in as cluster-admin), helm 3, python3. Works with macOS's bash 3.2.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/scripts/lib.sh"
# Under set -e a failing command would end the script without a word: name the step and line.
set -E
trap 'FAILED="line $LINENO: $BASH_COMMAND"' ERR
trap 'rc=$?; if [ "$rc" -ne 0 ] && [ -z "${DIED:-}" ]; then printf "%sERROR:%s stopped in step \"%s\" at %s (exit %s). Fix it and re-run: install.sh is safe to run again.\n" "$RED" "$RESET" "${CURRENT_STEP:-?}" "${FAILED:-an unknown command}" "$rc" >&2; fi' EXIT

VALUES_FILE="$ROOT/values.yaml"
EXTRA_SETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--values) VALUES_FILE=$2; shift 2 ;;
    --set) EXTRA_SETS+=(--set "$2"); shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
RELEASE_NS=rhoai-auto-install
# Settings install.sh works out from the cluster, added to every helm call.
DETECTED_SETS=()

helm_install() {  # helm_install <release> <chart>
  helm upgrade --install "$1" "$ROOT/charts/$2" -n "$RELEASE_NS" --create-namespace --wait=false \
    -f "$VALUES_FILE" ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"} ${DETECTED_SETS[@]+"${DETECTED_SETS[@]}"} >/dev/null
  info "helm release $1 ($2) applied"
}
ensure_namespace() {  # ensure_namespace <name>
  oc get namespace "$1" >/dev/null 2>&1 && return 0
  oc create namespace "$1" >/dev/null
  oc label namespace "$1" openshift.io/cluster-monitoring=true --overwrite >/dev/null
  info "namespace $1 created"
}
ensure_operatorgroup() {  # ensure_operatorgroup <namespace> <own|all>: only if the namespace has none
  [ -n "$(oc get operatorgroup -n "$1" -o name 2>/dev/null)" ] && return 0
  if [ "$2" = own ]; then
    printf 'apiVersion: operators.coreos.com/v1\nkind: OperatorGroup\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  targetNamespaces:\n    - %s\n' "$1" "$1" "$1" | oc apply -f - >/dev/null
  else
    printf 'apiVersion: operators.coreos.com/v1\nkind: OperatorGroup\nmetadata:\n  name: %s\n  namespace: %s\nspec: {}\n' "$1" "$1" | oc apply -f - >/dev/null
  fi
  info "OperatorGroup $1 created"
}
# The namespace and installed CSV of a package's Subscription, if any ("" when none).
sub_ns()  { oc get subscriptions.operators.coreos.com -A -o jsonpath="{range .items[?(@.spec.name==\"$1\")]}{.metadata.namespace}{end}" 2>/dev/null; }
sub_csv() { oc get subscriptions.operators.coreos.com -A -o jsonpath="{range .items[?(@.spec.name==\"$1\")]}{.status.installedCSV}{end}" 2>/dev/null; }
ours()    { [ "$(oc get subscriptions.operators.coreos.com "$2" -n "$1" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null)" = rhoai-operators ]; }

#################################################################################################
step "1/8 Preflight"
for tool in oc helm python3; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
oc whoami >/dev/null 2>&1 || die "not logged in: oc login first"
[ "$(oc auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] || die "$(oc whoami) is not cluster-admin"
SERVER=$(oc whoami --show-server)
OCP=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
version_lt "$OCP" 4.20 && die "OpenShift $OCP: 4.20 or later is needed (RHCL 1.4 and RHOAI 3.5)"
info "cluster $SERVER, OpenShift $OCP, user $(oc whoami)"
[ -n "$(oc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}')" ] \
  || die "no default StorageClass (the MaaS Postgres needs a volume)"

load_values ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"}
MAAS=$(values "v['maas']['enabled']"); GPU=$(values "v['gpu']['enabled']"); MON=$(values "v['monitoring']['enabled']")
DOMAIN=$(values "v['cluster']['appsDomain']")
[ -n "$DOMAIN" ] || { DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}'); DETECTED_SETS+=(--set "cluster.appsDomain=$DOMAIN"); }
CERT=$(values "v['cluster']['ingressCertName']")
if [ -z "$CERT" ]; then
  CERT=$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null || true)
  CERT=${CERT:-router-certs-default}
  DETECTED_SETS+=(--set "cluster.ingressCertName=$CERT")
fi
info "apps domain $DOMAIN, ingress certificate $CERT; maas=$MAAS gpu=$GPU monitoring=$MON"
PLATFORM=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}')
if [ "$GPU" = true ] && [ "$PLATFORM" != AWS ]; then
  warn "platform is $PLATFORM: the GPU operators are installed, but GPU MachineSets are AWS only and are skipped"
fi

# Operators someone else already subscribed are left alone, after a version check on the pinned two.
check_existing() {  # check_existing <values key> <package> [pinned CSV]
  local ns csv; ns=$(sub_ns "$2"); [ -z "$ns" ] && return 0
  ours "$ns" "$(oc get subscriptions.operators.coreos.com -n "$ns" -o jsonpath="{range .items[?(@.spec.name==\"$2\")]}{.metadata.name}{end}")" && return 0
  csv=$(sub_csv "$2")
  DETECTED_SETS+=(--set "operators.$1.install=false")
  info "$2 already installed by someone else ($ns, ${csv:-installing}): left alone"
  if [ -n "${3:-}" ] && [ -n "$csv" ] && version_lt "$(csv_version "$csv")" "$(csv_version "$3")"; then
    die "$2 is at $csv, older than the pinned $3. Upgrade it (see docs/troubleshooting.md), then re-run."
  fi
}
check_existing certManager openshift-cert-manager-operator
check_existing leaderWorkerSet leader-worker-set
check_existing rhoai rhods-operator "$(values "v['operators']['rhoai']['startingCSV']")"
[ "$MAAS" = true ] && check_existing rhcl rhcl-operator "$(values "v['operators']['rhcl']['startingCSV']")"
[ "$GPU" = true ] && { check_existing nfd nfd; check_existing gpuOperator gpu-operator-certified; }
[ "$MON" = true ] && check_existing observability cluster-observability-operator
if [ "$MAAS" = true ] && oc get gatewayclass openshift-default >/dev/null 2>&1 \
   && [ "$(oc get gatewayclass openshift-default -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')" != rhoai-platform-config ]; then
  DETECTED_SETS+=(--set maas.createGatewayClass=false); info "GatewayClass openshift-default already exists: kept"
fi
load_values ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"} ${DETECTED_SETS[@]+"${DETECTED_SETS[@]}"}

#################################################################################################
step "2/8 Operators"
ensure_namespace "$RELEASE_NS"
[ "$(values "v['operators']['certManager']['install']")" = true ] && { ensure_namespace cert-manager-operator; ensure_operatorgroup cert-manager-operator own; }
[ "$(values "v['operators']['leaderWorkerSet']['install']")" = true ] && { ensure_namespace openshift-lws-operator; ensure_operatorgroup openshift-lws-operator own; }
[ "$(values "v['operators']['rhoai']['install']")" = true ] && { ensure_namespace redhat-ods-operator; ensure_operatorgroup redhat-ods-operator all; }
if [ "$GPU" = true ]; then
  [ "$(values "v['operators']['nfd']['install']")" = true ] && { ensure_namespace openshift-nfd; ensure_operatorgroup openshift-nfd own; }
  [ "$(values "v['operators']['gpuOperator']['install']")" = true ] && { ensure_namespace nvidia-gpu-operator; ensure_operatorgroup nvidia-gpu-operator own; }
fi
[ "$MON" = true ] && [ "$(values "v['operators']['observability']['install']")" = true ] && { ensure_namespace openshift-cluster-observability-operator; ensure_operatorgroup openshift-cluster-observability-operator all; }
helm_install rhoai-operators operators

# Pinned operators: approve only the InstallPlan that installs exactly the pinned CSV, so a
# later release never slips in.
approve_pinned() {  # approve_pinned <namespace> <package> <csv>
  local ip installed; installed=$(sub_csv "$2")
  # Installed already (a re-run): nothing to approve, and OLM may have pruned the old InstallPlan.
  [ -n "$installed" ] && { info "$2: $installed installed"; return 0; }
  wait_for "InstallPlan for $3" 600 sh -c "oc get installplan -n $1 -o jsonpath='{range .items[*]}{.spec.clusterServiceVersionNames}{\"\\n\"}{end}' | grep -q '\"$3\"'"
  ip=$(oc get installplan -n "$1" -o jsonpath="{range .items[?(@.spec.approved==false)]}{.metadata.name} {.spec.clusterServiceVersionNames}{\"\n\"}{end}" | grep "\"$3\"" | awk '{print $1}' | head -1 || true)
  [ -n "$ip" ] && { oc patch installplan "$ip" -n "$1" --type merge -p '{"spec":{"approved":true}}' >/dev/null; info "approved InstallPlan $ip ($3)"; }
  return 0
}
[ "$(values "v['operators']['rhoai']['install']")" = true ] && approve_pinned redhat-ods-operator rhods-operator "$(values "v['operators']['rhoai']['startingCSV']")"
[ "$MAAS" = true ] && [ "$(values "v['operators']['rhcl']['install']")" = true ] && approve_pinned openshift-operators rhcl-operator "$(values "v['operators']['rhcl']['startingCSV']")"

csv_succeeded() {  # csv_succeeded <package>
  local ns csv; ns=$(sub_ns "$1"); csv=$(sub_csv "$1")
  [ -n "$csv" ] && [ "$(oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]
}
PACKAGES="openshift-cert-manager-operator leader-worker-set rhods-operator"
[ "$MAAS" = true ] && PACKAGES="$PACKAGES rhcl-operator"
[ "$GPU" = true ] && PACKAGES="$PACKAGES nfd gpu-operator-certified"
[ "$MON" = true ] && PACKAGES="$PACKAGES cluster-observability-operator"
for p in $PACKAGES; do wait_for "operator $p Succeeded" 900 csv_succeeded "$p"; done

#################################################################################################
step "3/8 Platform configuration"
# User-workload monitoring (MaaS usage metrics need it): merge into an existing config.
CMC=$(oc get configmap cluster-monitoring-config -n openshift-monitoring -o jsonpath='{.data.config\.yaml}' 2>/dev/null || true)
if printf '%s' "$CMC" | grep -q 'enableUserWorkload: *true'; then
  info "user-workload monitoring already on"
elif [ -z "$CMC" ]; then
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cluster-monitoring-config\n  namespace: openshift-monitoring\ndata:\n  config.yaml: |\n    enableUserWorkload: true\n' | oc apply -f - >/dev/null
  info "user-workload monitoring turned on"
else
  NEW=$(printf '%s' "$CMC" | python3 -I -c "import sys,re; s=sys.stdin.read(); print(re.sub(r'(?m)^enableUserWorkload:.*$','enableUserWorkload: true',s) if re.search(r'(?m)^enableUserWorkload:',s) else 'enableUserWorkload: true\n'+s)")
  oc patch configmap cluster-monitoring-config -n openshift-monitoring --type merge -p "$(python3 -I -c 'import json,sys; print(json.dumps({"data":{"config.yaml":sys.argv[1]}}))' "$NEW")" >/dev/null
  info "user-workload monitoring turned on in the existing cluster-monitoring-config"
fi
[ "$MAAS" = true ] && { ensure_namespace kuadrant-system; ensure_namespace redhat-ai-gateway-infra; }
helm_install rhoai-platform-config platform-config

if [ "$MAAS" = true ]; then
  wait_for "GatewayClass openshift-default accepted (Istio provisioned)" 600 sh -c \
    "oc get gatewayclass openshift-default -o jsonpath='{.status.conditions[?(@.type==\"Accepted\")].status}' | grep -q True"
  # On a fresh cluster Kuadrant reports MissingDependency until it sees the Istio that the
  # GatewayClass brought; a restart of its operator makes it look again (rhoai-maas-guide).
  kuadrant_ready() { oc get kuadrant kuadrant -n kuadrant-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True; }
  if ! kuadrant_ready; then
    sleep 30
    if [ "$(oc get kuadrant kuadrant -n kuadrant-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null)" = MissingDependency ]; then
      info "Kuadrant MissingDependency: restarting its operator"
      oc delete pod -n openshift-operators -l app=kuadrant,control-plane=controller-manager >/dev/null 2>&1 || true
    fi
  fi
  wait_for "Kuadrant Ready" 600 kuadrant_ready
fi

#################################################################################################
if [ "$MAAS" = true ]; then
  step "4/8 MaaS platform: Authorino, Gateway, Postgres"
  wait_for "Authorino created by Kuadrant" 300 oc get authorino authorino -n kuadrant-system
  oc annotate service authorino-authorino-authorization -n kuadrant-system \
    service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert --overwrite >/dev/null
  wait_for "Authorino serving certificate" 120 oc get secret authorino-server-cert -n kuadrant-system
  oc patch authorino authorino -n kuadrant-system --type merge -p "{\"spec\":{\"replicas\":$(values "v['maas']['authorinoReplicas']"),\"listener\":{\"tls\":{\"enabled\":true,\"certSecretRef\":{\"name\":\"authorino-server-cert\"}}}}}" >/dev/null
  oc set env deployment/authorino -n kuadrant-system \
    SSL_CERT_FILE=/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt \
    REQUESTS_CA_BUNDLE=/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt >/dev/null
  info "Authorino: TLS listener, $(values "v['maas']['authorinoReplicas']") replicas, service CA trusted"
  # The RHOAI operator creates its applications namespace with default-dsci.
  wait_for "namespace redhat-ods-applications" 300 oc get namespace redhat-ods-applications
  helm_install rhoai-maas maas
  wait_for "Postgres available" 300 oc wait --for=condition=Available deployment/postgres -n redhat-ods-applications --timeout=5s
  wait_for "MaaS Gateway programmed" 600 sh -c \
    "oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type==\"Programmed\")].status}' | grep -q True"
else
  step "4/8 MaaS platform: skipped (maas.enabled=false)"
fi

#################################################################################################
step "5/8 DataScienceCluster"
wait_for "default-dsci created by the RHOAI operator" 300 oc get dscinitialization default-dsci
# Hand the operator-created DSCI to Helm, so the release can own and update it.
oc label dscinitialization default-dsci app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
oc annotate dscinitialization default-dsci meta.helm.sh/release-name=rhoai-platform meta.helm.sh/release-namespace="$RELEASE_NS" --overwrite >/dev/null
helm_install rhoai-platform platform
wait_for "DataScienceCluster Ready" 1500 sh -c \
  "oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -q True"

#################################################################################################
if [ "$MAAS" = true ]; then
  step "6/8 MaaS API"
  wait_for "maas-api available" 600 sh -c "oc get deployment -A --field-selector metadata.name=maas-api -o jsonpath='{.items[0].status.availableReplicas}' | grep -q '[1-9]'"
  # The dashboard's Gen AI Studio and Models-as-a-Service pages, and Observe & monitor (the MaaS
  # usage dashboards, which need the monitoring layer).
  oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
    -p "{\"spec\":{\"dashboardConfig\":{\"genAiStudio\":true,\"modelAsService\":true,\"observabilityDashboard\":$MON}}}" >/dev/null 2>&1 \
    && info "dashboard: Gen AI Studio, Models-as-a-Service on; Observe & monitor $MON" || warn "could not set the dashboard flags"
else
  step "6/8 MaaS API: skipped"
fi

#################################################################################################
if [ "$GPU" = true ]; then
  step "7/8 GPU layer"
  helm_install rhoai-gpu gpu
  if [ "$PLATFORM" = AWS ]; then
    python3 -I "$ROOT/scripts/gpu-machinesets.py" --replicas "$(values "v['gpu']['replicas']")" \
      --specs "$(values "v['gpu']['machineSets']")"
  fi
else
  step "7/8 GPU layer: skipped (gpu.enabled=false)"
fi

#################################################################################################
step "8/8 Verify"
"$ROOT/verify.sh" -f "$VALUES_FILE" ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"}
