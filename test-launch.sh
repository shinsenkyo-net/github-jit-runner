#!/usr/bin/env bash
# Offline checks for launch.sh run mode: how preflight and supervision handle
# failed or malformed GitHub responses (retried) and refusals (fatal at once).
# A fake gh serves canned responses, a fake kubectl accepts the preflight and
# the lock; no cluster or GitHub. Needs bash, jq, yq.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "launch: $*" >&2; [[ ! -s $tmp/log ]] || sed 's/^/  | /' "$tmp/log" >&2; exit 1; }

# --- fakes ------------------------------------------------------------------------
# `gh api [--paginate] PATH [--jq EXPR]`: the body comes from $FAKE/r/KEY.N for the
# Nth call of PATH, else $FAKE/r/KEY (KEY is PATH with / ? & = as _). A body whose
# first line is "HTTP <code>" fails like gh on an HTTP error. Without --jq the body
# is printed as is (gh does not check it); with --jq it goes through jq, so a
# non-JSON body fails like gh's own parser. Every call is logged.
mkdir -p "$tmp/bin" "$tmp/fake"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
path= expr=
shift   # api
while (($#)); do
  case $1 in --paginate) ;; --jq) expr=$2; shift ;; --method) shift ;; *) path=$1 ;; esac
  shift
done
key=$(tr '/?&=' '____' <<<"$path")
echo "$key" >>"$FAKE/calls"
n=$(grep -cxF "$key" "$FAKE/calls")
body=$FAKE/r/$key.$n
[[ -e $body ]] || body=$FAKE/r/$key
[[ -e $body ]] || { echo "fake gh: no response for $path" >&2; exit 1; }
if [[ $(head -n1 "$body") =~ ^HTTP\ ([0-9]+) ]]; then
  echo "gh: $(sed -n 2p "$body") (HTTP ${BASH_REMATCH[1]})" >&2; exit 1
fi
if [[ -z $expr ]]; then cat "$body"; exit; fi
out=$(jq -r "$expr" "$body" 2>/dev/null) || { echo "invalid character in response body" >&2; exit 1; }
[[ -z $out ]] || printf '%s\n' "$out"
GH
# kubectl: the node is Ready, everything else exists, the lock gets a UID.
cat >"$tmp/bin/kubectl" <<'KC'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/kubectl"
case " $* " in
  *" get node "*) echo '{"spec": {}, "status": {"conditions": [{"type": "Ready", "status": "True"}]}}' ;;
  *" create configmap "*) echo lock-uid ;;
  *" delete --raw "*) cat >/dev/null ;;
esac
KC
chmod +x "$tmp/bin/gh" "$tmp/bin/kubectl"
export FAKE=$tmp/fake PATH="$tmp/bin:$PATH" GITHUB_JIT_RETRY_DELAY=0 GITHUB_JIT_HOLDER=test

sha=$(printf '%040d' 1)
cat >"$tmp/repos.yaml" <<'YAML'
repos:
  o/r: {label_prefix: jit, workflows: [.github/workflows/ci.yml]}
YAML
REPO=repos_o_r RUN=repos_o_r_actions_runs_1 JOBS=repos_o_r_actions_runs_1_jobs_per_page_100
RUNNERS=repos_o_r_actions_runners_per_page_100

run() { # [jq edit]: the run as GitHub reports it
  jq -n --arg sha "$sha" '{id: 1, event: "push", head_branch: "main", path: ".github/workflows/ci.yml",
    head_sha: $sha, run_attempt: 1, status: "in_progress", conclusion: null,
    head_repository: {full_name: "o/r"}} | '"${1:-.}"
}
jobs() { # status [conclusion]: one job asking for this attempt's label
  jq -n --arg st "$1" --arg c "${2:-}" '{total_count: 1, jobs: [{status: $st,
    conclusion: (if $c == "" then null else $c end), labels: ["self-hosted", "Linux", "X64", "jit-1-1"]}]}'
}
reset() {
  rm -rf "$FAKE"; mkdir -p "$FAKE/r"
  echo '{"visibility": "private", "full_name": "o/r"}' >"$FAKE/r/$REPO"
  run >"$FAKE/r/$RUN"
  jobs completed success >"$FAKE/r/$JOBS"
  echo '{"total_count": 0, "runners": []}' >"$FAKE/r/$RUNNERS"
}
set_r() { printf '%s\n' "$3" >"$FAKE/r/$1${2:+.$2}"; }   # key call-number body
launch() { # exit code; output in $tmp/log
  local code=0
  ./launch.sh run --executors examples/executors.yaml --executor vm-node --allowlist "$tmp/repos.yaml" \
    --repo o/r --run-id 1 --sha "$sha" --minutes 5 >"$tmp/log" 2>&1 || code=$?
  echo "$code"
}
calls() { grep -cxF "$1" "$FAKE/calls" || true; }
retries() { grep -c 'GitHub call failed' "$tmp/log" || true; }
lock_released() { grep -q 'delete --raw /api/v1/namespaces/github-runners/configmaps/github-jit-lock' "$FAKE/kubectl"; }

# --- transient failures are retried ----------------------------------------------------
# Preflight: one HTTP 503 on the repository. Supervision: an HTTP 504 on the run,
# then a non-JSON 200 and an HTTP 502 on its jobs, then the job is done.
reset
set_r "$REPO" 1 $'HTTP 503\nService Unavailable'
set_r "$RUN" 2 $'HTTP 504\nWe could not respond to your request in time.'
set_r "$JOBS" 1 '<html>no healthy upstream</html>'
set_r "$JOBS" 2 $'HTTP 502\nServer Error'
code=$(launch)
[[ $code == 0 ]] || fail "transient failures: exited $code"
grep -q 'Jobs for jit-1-1 completed: success' "$tmp/log" || fail "transient failures: job verdict not reached"
grep -q 'approval check: GitHub call failed (1/6), retrying in 0s: gh: Service Unavailable (HTTP 503)' "$tmp/log" ||
  fail "preflight 503 not logged with its reason"
grep -q 'approval check: GitHub call failed (1/6), .*HTTP 504' "$tmp/log" || fail "supervision 504 not logged"
grep -q 'job check: GitHub call failed (1/6), .*jobs: malformed response: <html>no healthy upstream' "$tmp/log" ||
  fail "non-JSON jobs body not logged as malformed"
grep -q 'job check: GitHub call failed (2/6), .*HTTP 502' "$tmp/log" || fail "502 on jobs not logged"
grep -q 'job check: GitHub recovered after 2 failed calls' "$tmp/log" || fail "recovery not logged"
[[ $(retries) == 4 ]] || fail "expected 4 retries, got $(retries)"
[[ $(grep -c 'GitHub call failed' "$tmp/log") == $(grep -c '^launch: .*GitHub call failed' "$tmp/log") ]] ||
  fail "a retry is not logged on one line"
lock_released || fail "lock not released after a successful run"
echo "supervision: 503/504/502 and a non-JSON body retried, run completes"

# A failed runner check is no longer read as "no stale runner": it is retried, and
# a runner found on the retry still stops the launch.
reset
jobs queued >"$FAKE/r/$JOBS"
set_r "$RUNNERS" 1 $'HTTP 502\nServer Error'
echo '{"total_count": 1, "runners": [{"id": 7, "labels": [{"name": "jit-1-1"}]}]}' >"$FAKE/r/$RUNNERS"
code=$(launch)
[[ $code != 0 ]] || fail "stale runner after a failed runner check: launch succeeded"
grep -q 'runner check: GitHub call failed (1/6)' "$tmp/log" || fail "runner check failure not retried"
grep -q 'a runner already advertises this attempt' "$tmp/log" || fail "stale runner not refused"
! grep -q ' create -f -' "$FAKE/kubectl" || fail "a Job was created despite a stale runner"
echo "runner check: failure retried, stale runner still refused"

# --- refusals stay fatal and immediate ---------------------------------------------------
refused() { # description pattern: launch must fail with pattern, no retries, lock released
  local code
  code=$(launch)
  [[ $code != 0 ]] || fail "$1: launch succeeded"
  grep -q "$2" "$tmp/log" || fail "$1: expected '$2'"
  lock_released || fail "$1: lock not released"
}
for case in \
  '.head_sha = "'"$(printf '%040d' 2)"'"|run SHA does not match' \
  '.head_repository.full_name = "fork/r"|fork workflow runs are not accepted' \
  '.path = ".github/workflows/other.yml"|workflow is not in the reviewed allowlist' \
  '.run_attempt = 2|run attempt changed'; do
  edit=${case%%|*} want=${case#*|}
  reset; set_r "$RUN" 2 "$(run "$edit")"
  refused "$want" "$want"
  [[ $(retries) == 0 ]] || fail "$want: refusal was retried"
  [[ $(calls "$RUN") == 2 ]] || fail "$want: run read $(calls "$RUN") times, expected 2"
done
echo "supervision: SHA change, fork, workflow and attempt changes refused at once"

# A refusal right after a transient failure is still a refusal, not another retry.
reset
set_r "$RUN" 2 $'HTTP 504\nGateway Timeout'
set_r "$RUN" 3 "$(run '.head_repository.full_name = "fork/r"')"
refused "refusal after a 504" 'fork workflow runs are not accepted'
[[ $(retries) == 1 ]] || fail "refusal after a 504: expected 1 retry, got $(retries)"
echo "supervision: refusal after a transient failure ends the launch"

# --- persistent failure: give up, clean up, never launch --------------------------------
reset
set_r "$RUN" 1 "$(run)"
set_r "$RUN" '' $'HTTP 504\nGateway Timeout'
refused "persistent 504" 'approval check: GitHub still failing after 6 calls: .*HTTP 504'
[[ $(retries) == 5 ]] || fail "persistent 504: expected 5 retries, got $(retries)"
grep -q 'launch: approval check failed' "$tmp/log" || fail "persistent 504: no final error"
echo "supervision: persistent failure gives up after 6 calls and releases the lock"

reset
set_r "$RUN" '' 'not json'
code=$(launch)
[[ $code != 0 ]] || fail "preflight on a malformed run: launch succeeded"
grep -q 'launch: run not approved' "$tmp/log" || fail "preflight on a malformed run: wrong error"
[[ $(calls "$RUN") == 6 ]] || fail "preflight on a malformed run: run read $(calls "$RUN") times, expected 6"
! grep -qs 'create configmap' "$FAKE/kubectl" || fail "preflight on a malformed run: lock created"
echo "preflight: malformed run retried, then refused without taking the lock"
