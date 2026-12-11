#!/usr/bin/env bash
# rhoai-auto-install: install the Red Hat OpenShift AI platform on a clean OpenShift cluster.
#
#   ./install.sh                     everything values.yaml enables
#   ./install.sh -f my-values.yaml   your settings on top of values.yaml (-f can repeat)
#   ./install.sh --set gpu.enabled=false
#
# The order follows rhoai-maas-guide's setup-maas.sh (operators, platform config, MaaS
# database, DataScienceCluster); each step waits for the last. Safe to re-run: existing
# namespaces, OperatorGroups and GPU MachineSets are kept, the Helm releases are upgraded.
# Needs: oc (logged in as cluster-admin), helm 3, python3, curl. Works with macOS's bash 3.2.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/scripts/lib.sh"
WORK=$(mktemp -d)
# Under set -e a failing command would end the script without a word: name the step and line.
set -E
trap 'FAILED="line $LINENO: $BASH_COMMAND"' ERR
trap 'rc=$?; rm -rf "$WORK"; if [ "$rc" -ne 0 ] && [ -z "${DIED:-}" ]; then printf "%sERROR:%s stopped in step \"%s\" at %s (exit %s). Fix it and re-run: install.sh is safe to run again.\n" "$RED" "$RESET" "${CURRENT_STEP:-?}" "${FAILED:-an unknown command}" "$rc" >&2; fi' EXIT

# values.yaml always comes first; -f files are layered on top of it, in order.
VALUE_ARGS=(-f "$ROOT/values.yaml")
USER_VALUES=()
EXTRA_SETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--values) VALUE_ARGS+=(-f "$2"); USER_VALUES+=(-f "$2"); shift 2 ;;
    --set) EXTRA_SETS+=(--set "$2"); shift 2 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
RELEASE_NS=rhoai-auto-install
# Settings install.sh works out from the cluster, added to every helm call.
DETECTED_SETS=()

helm_install() {  # helm_install <release> <chart>
  helm upgrade --install "$1" "$ROOT/charts/$2" -n "$RELEASE_NS" --create-namespace --wait=false \
    "${VALUE_ARGS[@]}" ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"} ${DETECTED_SETS[@]+"${DETECTED_SETS[@]}"} >/dev/null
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
# An object exists and none of this installer's Helm releases (rhoai-*) owns it.
foreign() {  # foreign <resource> <name> [namespace]
  local rel
  oc get "$1" "$2" ${3:+-n "$3"} >/dev/null 2>&1 || return 1
  rel=$(oc get "$1" "$2" ${3:+-n "$3"} -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null || true)
  case "$rel" in rhoai-*) return 1 ;; esac
  return 0
}
foreign_any() {  # foreign_any <resource>: some object of that kind, in any namespace, is not ours
  oc get "$1" -A -o jsonpath='{range .items[*]}{.metadata.annotations.meta\.helm\.sh/release-name}{"|"}{end}' 2>/dev/null \
    | awk -F'|' '{ for (i = 1; i < NF; i++) if ($i !~ /^rhoai-/) found = 1 } END { exit !found }'
}
# Unapproved InstallPlans in a namespace, one per line: "<name> <csv> <csv>...".
pending_plans() {
  oc get installplan -n "$1" -o jsonpath='{range .items[?(@.spec.approved==false)]}{.metadata.name}{" "}{.spec.clusterServiceVersionNames[*]}{"\n"}{end}' 2>/dev/null || true
}
approve_plan() {  # approve_plan <namespace> <installplan>
  oc patch installplan "$2" -n "$1" --type merge -p '{"spec":{"approved":true}}' >/dev/null
}

#################################################################################################
step "1/8 Preflight"
for tool in oc helm python3 curl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
HELM_VERSION=$(helm version --template '{{.Version}}' 2>/dev/null || true)
case "$HELM_VERSION" in
  v3.*) ;;
  *) [ "${ALLOW_HELM4:-}" = true ] || die "helm ${HELM_VERSION:-?}: this installer is tested with Helm 3 (https://helm.sh/docs/intro/install). Set ALLOW_HELM4=true to try anyway." ;;
esac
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

# Objects this installer would create but that someone else already made: stop now, before
# anything changes, rather than fail halfway through.
CONFLICTS=""
for dsc in $(oc get datasciencecluster -o name 2>/dev/null); do
  foreign datasciencecluster "${dsc##*/}" && CONFLICTS="$CONFLICTS
    DataScienceCluster ${dsc##*/} (a cluster can have only one)"
done
if [ "$MAAS" = true ]; then
  foreign gateway maas-default-gateway openshift-ingress && CONFLICTS="$CONFLICTS
    Gateway openshift-ingress/maas-default-gateway"
  foreign deployment postgres redhat-ods-applications && CONFLICTS="$CONFLICTS
    Deployment redhat-ods-applications/postgres"
  for k in $(oc get kuadrant -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}' 2>/dev/null); do
    [ "$k" = kuadrant-system/kuadrant ] || CONFLICTS="$CONFLICTS
    Kuadrant $k (this installer expects kuadrant-system/kuadrant)"
  done
fi
[ -z "$CONFLICTS" ] || die "the cluster already has objects this installer would create:$CONFLICTS
  It expects a cluster where OpenShift AI and MaaS are not set up yet, or that it set up itself.
  Remove them, or use a clean cluster."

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
if [ -z "$(sub_ns openshift-cert-manager-operator)" ] && oc get crd certificates.cert-manager.io >/dev/null 2>&1; then
  DETECTED_SETS+=(--set operators.certManager.install=false); info "cert-manager found (not installed through OLM): left alone"
fi
check_existing leaderWorkerSet leader-worker-set
check_existing rhoai rhods-operator "$(values "v['operators']['rhoai']['startingCSV']")"
[ "$MAAS" = true ] && check_existing rhcl rhcl-operator "$(values "v['operators']['rhcl']['startingCSV']")"
[ "$GPU" = true ] && { check_existing nfd nfd; check_existing gpuOperator gpu-operator-certified; }
[ "$MON" = true ] && check_existing observability cluster-observability-operator
# Their instances too: a Helm release cannot take over an object someone else made.
foreign leaderworkersetoperator cluster && { DETECTED_SETS+=(--set instances.leaderWorkerSet=false); info "LeaderWorkerSetOperator cluster already exists: kept"; }
if [ "$MAAS" = true ]; then
  foreign kuadrant kuadrant kuadrant-system && { DETECTED_SETS+=(--set instances.kuadrant=false); info "Kuadrant kuadrant-system/kuadrant already exists: kept"; }
  if oc get gatewayclass openshift-default >/dev/null 2>&1 \
     && [ "$(oc get gatewayclass openshift-default -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')" != rhoai-platform-config ]; then
    DETECTED_SETS+=(--set maas.createGatewayClass=false); info "GatewayClass openshift-default already exists: kept"
  fi
fi
if [ "$GPU" = true ]; then
  foreign_any nodefeaturediscoveries.nfd.openshift.io && { DETECTED_SETS+=(--set instances.nfd=false); info "a NodeFeatureDiscovery already exists: kept"; }
  foreign_any clusterpolicies.nvidia.com && { DETECTED_SETS+=(--set instances.clusterPolicy=false); info "a GPU ClusterPolicy already exists: kept"; }
fi
# A custom CA bundle in an existing DSCI (a proxy or corporate CA) is carried over, not wiped.
CA=$(oc get dscinitialization default-dsci -o jsonpath='{.spec.trustedCABundle.customCABundle}' 2>/dev/null || true)
if [ -n "$CA" ]; then
  python3 -I -c 'import json,sys; print(json.dumps({"trustedCABundle": {"customCABundle": sys.argv[1]}}))' "$CA" > "$WORK/dsci-ca.json"
  DETECTED_SETS+=(-f "$WORK/dsci-ca.json"); info "DSCInitialization custom CA bundle: kept"
fi
load_values ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"} ${DETECTED_SETS[@]+"${DETECTED_SETS[@]}"}
if [ "$MAAS" = true ] && [ "$(values "v['operators']['rhcl']['install']")" = false ]; then
  WANT_TIMEOUT=$(values "v['operators']['rhcl']['authServiceTimeout']")
  [ "$(oc get subscriptions.operators.coreos.com -A -o jsonpath='{range .items[?(@.spec.name=="rhcl-operator")]}{.spec.config.env[?(@.name=="AUTH_SERVICE_TIMEOUT")].value}{end}' 2>/dev/null)" = "$WANT_TIMEOUT" ] \
    || warn "rhcl-operator has no AUTH_SERVICE_TIMEOUT=$WANT_TIMEOUT in its Subscription's spec.config.env: the gateway's auth calls time out after 200ms, and verify.sh will fail on it. Add it there."
fi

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

# Pinned operators (Manual approval): approve only an InstallPlan that installs exactly the pinned
# CSV and nothing outside the allowed list. One Manual Subscription makes OLM hold every
# InstallPlan in its namespace, so a plan in openshift-operators can carry other operators'
# upgrades too; those are left for a person to approve.
EXPECTED_CSV=""
approve_pinned() {  # approve_pinned <namespace> <package> <pinned CSV> <CSVs allowed in the same plan: regex>
  local ns=$1 pkg=$2 pin=$3 allowed=$4 installed start failed name csvs c other
  EXPECTED_CSV=$pin
  installed=$(sub_csv "$pkg")
  if [ "$installed" = "$pin" ]; then info "$pkg: $pin installed"; return 0; fi
  if [ -n "$installed" ] && version_lt "$(csv_version "$pin")" "$(csv_version "$installed")"; then
    EXPECTED_CSV=""; warn "$pkg is at $installed, newer than the pin $pin: left as it is (pin $installed in your values)"; return 0
  fi
  start=$(date +%s)
  while :; do
    failed=$(oc get subscriptions.operators.coreos.com -n "$ns" -o jsonpath="{range .items[?(@.spec.name==\"$pkg\")]}{.status.conditions[?(@.type==\"ResolutionFailed\")].status}{\"|\"}{.status.conditions[?(@.type==\"ResolutionFailed\")].message}{end}" 2>/dev/null || true)
    case "$failed" in "True|"*) die "OLM cannot resolve $pkg $pin: ${failed#True|}" ;; esac
    while read -r name csvs; do
      [ -n "$name" ] || continue
      case " $csvs " in
        *" $pin "*)
          for c in $csvs; do
            printf '%s\n' "$c" | grep -Eq "$allowed" || die "InstallPlan $name in $ns would also install $c, not only $pkg. Check it, approve it yourself if that is intended (oc patch installplan $name -n $ns --type merge -p '{\"spec\":{\"approved\":true}}'), then re-run."
          done
          approve_plan "$ns" "$name"; info "approved InstallPlan $name ($csvs)"; return 0 ;;
        *" $pkg."*)
          other=$(printf '%s\n' $csvs | grep "^$pkg\." | head -1)
          die "OLM offers $other for $pkg, not the pinned $pin (that is where its upgrade graph goes). Pin $other in values.yaml, or approve InstallPlan $name in $ns yourself." ;;
      esac
    done <<EOF
$(pending_plans "$ns")
EOF
    [ $(( $(date +%s) - start )) -lt 600 ] || die "timed out after 600s waiting for an InstallPlan with $pin in $ns"
    sleep 10
  done
}
RHOAI_EXPECT=""; RHCL_EXPECT=""
if [ "$(values "v['operators']['rhoai']['install']")" = true ]; then
  approve_pinned redhat-ods-operator rhods-operator "$(values "v['operators']['rhoai']['startingCSV']")" '^rhods-operator\.'
  RHOAI_EXPECT=$EXPECTED_CSV
fi
if [ "$MAAS" = true ] && [ "$(values "v['operators']['rhcl']['install']")" = true ]; then
  approve_pinned openshift-operators rhcl-operator "$(values "v['operators']['rhcl']['startingCSV']")" '^(rhcl|authorino|limitador|dns)-operator\.'
  RHCL_EXPECT=$EXPECTED_CSV
fi

csv_succeeded() {  # csv_succeeded <package> [the CSV it must be at]
  local ns csv; ns=$(sub_ns "$1"); csv=$(sub_csv "$1")
  [ -n "$csv" ] || return 1
  [ -z "${2:-}" ] || [ "$csv" = "$2" ] || return 1
  [ "$(oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]
}
# Wait for the operators we install, and for those someone else subscribed.
PACKAGES=""
want() {  # want <values key> <package>
  if [ "$(values "v['operators']['$1']['install']")" = true ] || [ -n "$(sub_ns "$2")" ]; then PACKAGES="$PACKAGES $2"; fi
}
want certManager openshift-cert-manager-operator
want leaderWorkerSet leader-worker-set
want rhoai rhods-operator
[ "$MAAS" = true ] && want rhcl rhcl-operator
[ "$GPU" = true ] && { want nfd nfd; want gpuOperator gpu-operator-certified; }
[ "$MON" = true ] && want observability cluster-observability-operator
for p in $PACKAGES; do
  case "$p" in rhods-operator) e=$RHOAI_EXPECT ;; rhcl-operator) e=$RHCL_EXPECT ;; *) e="" ;; esac
  wait_for "operator $p${e:+ at $e} Succeeded" 900 csv_succeeded "$p" "$e"
done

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
  # OpenShift 4.20 installs Service Mesh 3 for the GatewayClass through OLM in openshift-operators,
  # where RHCL's Manual Subscription makes OLM hold that InstallPlan too: approve a plan that holds
  # nothing but Service Mesh. (4.21 provisions Istio without OLM.)
  gatewayclass_accepted() { oc get gatewayclass openshift-default -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null | grep -q True; }
  start=$(date +%s)
  until gatewayclass_accepted; do
    while read -r name csvs; do
      [ -n "$name" ] || continue
      ossm_only=1
      for c in $csvs; do case "$c" in servicemeshoperator3.*) ;; *) ossm_only=0 ;; esac; done
      if [ "$ossm_only" = 1 ]; then approve_plan openshift-operators "$name"; info "approved InstallPlan $name ($csvs) for the GatewayClass"; fi
    done <<EOF
$(pending_plans openshift-operators)
EOF
    [ $(( $(date +%s) - start )) -lt 600 ] || die "timed out after 600s waiting for: GatewayClass openshift-default accepted"
    sleep 10
  done
  info "ok: GatewayClass openshift-default accepted (Istio provisioned) ($(( $(date +%s) - start ))s)"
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
  oc rollout status deployment/authorino -n kuadrant-system --timeout=300s >/dev/null \
    || die "Authorino did not finish rolling out in 5 minutes (oc get pods -n kuadrant-system)"
  info "Authorino: TLS listener, $(values "v['maas']['authorinoReplicas']") replicas ready, service CA trusted"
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
"$ROOT/verify.sh" ${USER_VALUES[@]+"${USER_VALUES[@]}"} ${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"}
