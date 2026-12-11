# Shared by install.sh and verify.sh. bash 3.2 compatible (macOS).

if [ -t 1 ]; then BOLD=$'\033[1m'; RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
else BOLD=; RED=; GREEN=; YELLOW=; RESET=; fi
step() { CURRENT_STEP=$*; printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    %sWARNING:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { DIED=1; printf '%sERROR:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

# wait_for <description> <timeout seconds> <command...>: retries every 10 s until it succeeds.
wait_for() {
  local what=$1 timeout=$2 start; shift 2
  start=$(date +%s)
  until "$@" >/dev/null 2>&1; do
    if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then die "timed out after ${timeout}s waiting for: $what"; fi
    sleep 10
  done
  info "ok: $what ($(( $(date +%s) - start ))s)"
}

# values <python expression on v>: reads the merged values (values.yaml plus --set) as JSON.
values() {
  python3 -I -c "import json,sys; v=json.loads(sys.stdin.read()); r=($1); print(json.dumps(r) if isinstance(r,(dict,list)) else ('' if r is None else (str(r).lower() if isinstance(r,bool) else r)))" <<<"$VALUES_JSON"
}
# load_values [--set ...]: VALUE_ARGS (set by the caller) holds -f values.yaml plus any -f files.
load_values() {
  VALUES_JSON=$(helm template v "$ROOT/scripts/values-json" "${VALUE_ARGS[@]}" "$@" | grep -v -e '^#' -e '^---' | tr -d '\n') \
    || die "could not read the values files (${VALUE_ARGS[*]})"
}

# Version compare: version_lt 1.4.3 1.4.4 is true.
version_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }
# The version in a CSV name: rhcl-operator.v1.4.4 -> 1.4.4, rhods-operator.3.5.4 -> 3.5.4.
csv_version() { printf '%s' "$1" | sed 's/^[^.]*\.//; s/^v//'; }
