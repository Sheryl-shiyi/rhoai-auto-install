#!/usr/bin/env bash
# Check that the platform is what apps on top of it (maas-pulse) expect. Read-only.
#   ./verify.sh [-f my-values.yaml]... [--set key=value]...   (the same settings install.sh got)
# Exits non-zero if any check fails.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/scripts/lib.sh"
VALUE_ARGS=(-f "$ROOT/values.yaml"); SETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--values) VALUE_ARGS+=(-f "$2"); shift 2 ;;
    --set) SETS+=(--set "$2"); shift 2 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
for tool in oc helm python3 curl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
load_values ${SETS[@]+"${SETS[@]}"}
MAAS=$(values "v['maas']['enabled']"); GPU=$(values "v['gpu']['enabled']"); MON=$(values "v['monitoring']['enabled']")
PASS=0; FAIL=0
ok()   { printf '    %sPASS%s  %s\n' "$GREEN" "$RESET" "$*"; PASS=$((PASS + 1)); }
bad()  { printf '    %sFAIL%s  %s\n' "$RED" "$RESET" "$*"; FAIL=$((FAIL + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
cond() { oc get "$1" "$2" ${3:+-n "$3"} -o jsonpath="{.status.conditions[?(@.type==\"$4\")].status}" 2>/dev/null | grep -q True; }
installed() { oc get subscriptions.operators.coreos.com -A -o jsonpath="{range .items[?(@.spec.name==\"$1\")]}{.status.installedCSV}{end}" 2>/dev/null; }
at_least() {  # at_least <package> <pinned csv>
  local csv; csv=$(installed "$1"); [ -n "$csv" ] && ! version_lt "$(csv_version "$csv")" "$(csv_version "$2")"
}

step "Operators"
RHOAI_PIN=$(values "v['operators']['rhoai']['startingCSV']")
check "RHOAI $(installed rhods-operator) (pinned ${RHOAI_PIN})" at_least rhods-operator "$RHOAI_PIN"
check "LeaderWorkerSet $(installed leader-worker-set)" test -n "$(installed leader-worker-set)"
check "cert-manager $(installed openshift-cert-manager-operator)" test -n "$(installed openshift-cert-manager-operator)"
if [ "$MAAS" = true ]; then
  RHCL_PIN=$(values "v['operators']['rhcl']['startingCSV']")
  check "RHCL $(installed rhcl-operator) (>= ${RHCL_PIN}, has the wasm-shim fix)" at_least rhcl-operator "$RHCL_PIN"
  TIMEOUT=$(oc get subscriptions.operators.coreos.com -A -o jsonpath='{range .items[?(@.spec.name=="rhcl-operator")]}{.spec.config.env[?(@.name=="AUTH_SERVICE_TIMEOUT")].value}{end}' 2>/dev/null)
  check "gateway auth timeout ${TIMEOUT:-unset} (want $(values "v['operators']['rhcl']['authServiceTimeout']"))" test "$TIMEOUT" = "$(values "v['operators']['rhcl']['authServiceTimeout']")"
fi

step "Platform"
check "DataScienceCluster Ready" cond datasciencecluster default-dsc "" Ready
check "DSCInitialization Ready" cond dscinitialization default-dsci "" Ready
check "user-workload monitoring on" sh -c "oc get configmap cluster-monitoring-config -n openshift-monitoring -o jsonpath='{.data.config\.yaml}' | grep -q 'enableUserWorkload: *true'"
for comp in modelregistry aipipelines; do
  if [ "$(values "v['components']['$comp']")" = true ]; then
    check "component $comp Managed" sh -c "oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.$comp.managementState}' | grep -q Managed"
  fi
done

if [ "$MAAS" = true ]; then
  step "MaaS platform"
  check "Kuadrant Ready" cond kuadrant kuadrant kuadrant-system Ready
  check "Authorino serving certificate present" oc get secret authorino-server-cert -n kuadrant-system
  WANT=$(values "v['maas']['authorinoReplicas']")
  check "Authorino ${WANT} replicas ready" sh -c "test \"\$(oc get deployment authorino -n kuadrant-system -o jsonpath='{.status.readyReplicas}')\" = $WANT"
  check "MaaS Gateway programmed" cond gateway maas-default-gateway openshift-ingress Programmed
  LIMIT=$(oc get pods -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway -o jsonpath='{.items[0].spec.containers[?(@.name=="istio-proxy")].resources.limits.memory}' 2>/dev/null)
  check "gateway istio-proxy memory limit ${LIMIT:-?} (want $(values "v['maas']['gatewayResources']['limits']['memory']"))" test "$LIMIT" = "$(values "v['maas']['gatewayResources']['limits']['memory']")"
  check "aigateway modelsAsAService Managed" sh -c "oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}' | grep -q Managed"
  check "Postgres available" sh -c "oc get deployment postgres -n redhat-ods-applications -o jsonpath='{.status.availableReplicas}' | grep -q 1"
  check "maas-api available" sh -c "oc get deployment -A --field-selector metadata.name=maas-api -o jsonpath='{.items[0].status.availableReplicas}' | grep -q '[1-9]'"
  HOST=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null)
  [ "$(values "v['components']['dashboard']")" = true ] && check "dashboard Gen AI Studio and Models-as-a-Service pages on" sh -c "oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications -o jsonpath='{.spec.dashboardConfig.genAiStudio} {.spec.dashboardConfig.modelAsService}' | grep -q 'true true'"
  [ "$MON" = true ] && [ "$(values "v['components']['dashboard']")" = true ] && check "dashboard Observe & monitor on" sh -c "oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications -o jsonpath='{.spec.dashboardConfig.observabilityDashboard}' | grep -q true"
  check "https://${HOST}/v1/models answers (401 without a credential)" sh -c "curl -sk -o /dev/null -w '%{http_code}' --max-time 10 https://${HOST}/v1/models | grep -q -e 401 -e 200"
fi

if [ "$GPU" = true ]; then
  step "GPU layer"
  check "NodeFeatureDiscovery instance" sh -c "oc get nodefeaturediscovery -A -o name | grep -q ."
  check "GPU ClusterPolicy" sh -c "oc get clusterpolicy -o name | grep -q ."
  PLATFORM=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}' 2>/dev/null)
  [ "$PLATFORM" = AWS ] || info "GPU MachineSets: not checked (platform ${PLATFORM:-unknown}; they are created on AWS only)"
  [ "$PLATFORM" = AWS ] && for t in $(values "' '.join(m['instanceType'] for m in v['gpu']['machineSets'])"); do
    check "GPU MachineSet for $t with the nvidia.com/gpu taint" sh -c \
      "oc get machinesets.machine.openshift.io -n openshift-machine-api -o json | python3 -I -c \"import json,sys; ms=[m for m in json.load(sys.stdin)['items'] if m['spec']['template']['spec']['providerSpec']['value'].get('instanceType')=='$t']; sys.exit(0 if ms and any(x.get('key')=='nvidia.com/gpu' for x in ms[0]['spec']['template']['spec'].get('taints',[])) else 1)\""
  done
  NODES=$(oc get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | grep -c '^[1-9]')
  info "GPU nodes with allocatable GPUs now: $NODES (MachineSets start at $(values "v['gpu']['replicas']") replicas)"
fi

printf '\n%sResult: %d passed, %d failed%s\n' "$BOLD" "$PASS" "$FAIL" "$RESET"
[ "$FAIL" -eq 0 ]
