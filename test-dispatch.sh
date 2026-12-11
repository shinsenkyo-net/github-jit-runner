#!/usr/bin/env bash
# Offline checks for dispatch.sh: which runs a poll selects, and how the loop
# survives failed or malformed GitHub responses. A fake gh serves canned
# responses; no cluster or GitHub. Needs bash, jq, yq.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "dispatch: $*" >&2; exit 1; }

# --- fake gh --------------------------------------------------------------------
# `gh api [--paginate] PATH --jq EXPR`: the body comes from $FAKE/r/KEY.N for the
# Nth call of PATH, else $FAKE/r/KEY (KEY is PATH with / ? & = as _). A body whose
# first line is "HTTP <code>" fails like gh on an HTTP error; any other body goes
# through jq, so a non-JSON body fails like gh's own parser. Every call is logged.
mkdir -p "$tmp/bin" "$tmp/fake/r"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
path= expr=
shift   # api
while (($#)); do
  case $1 in --paginate) ;; --jq) expr=$2; shift ;; *) path=$1 ;; esac
  shift
done
key=$(tr '/?&=' '____' <<<"$path")
echo "$key" >>"$FAKE/calls"
n=$(grep -cxF "$key" "$FAKE/calls")
body=$FAKE/r/$key.$n
[[ -e $body ]] || body=$FAKE/r/$key
[[ ! -e $FAKE/launched || ! -e $body.after-launch ]] || body=$body.after-launch
[[ -e $body ]] || { echo "fake gh: no response for $path" >&2; exit 1; }
if [[ $(head -n1 "$body") =~ ^HTTP\ ([0-9]+) ]]; then
  echo "gh: $(sed -n 2p "$body") (HTTP ${BASH_REMATCH[1]})" >&2; exit 1
fi
out=$(jq -r "${expr:-.}" "$body" 2>/dev/null) || { echo "invalid character in response body" >&2; exit 1; }
[[ -z $out ]] || printf '%s\n' "$out"
GH
chmod +x "$tmp/bin/gh"
export FAKE=$tmp/fake PATH="$tmp/bin:$PATH"

sha() { printf '%040x' "$1"; }
runs() { # status run-id...: canned run list
  local status=$1 i; shift
  for i; do
    jq -n --argjson id "$i" --arg sha "$(sha "$i")" --arg st "$status" \
      '{id: $id, run_attempt: 1, status: $st, head_sha: $sha}'
  done | jq -s '{total_count: length, workflow_runs: .}'
}
jobs() { # status label...: one job per label
  local status=$1; shift
  jq -n --arg st "$status" '{total_count: 1, jobs: [$ARGS.positional[]
    | {status: $st, labels: ["self-hosted", "Linux", "X64", .]}]}' --args "$@"
}
reset() { rm -rf "$FAKE/r" "$FAKE/calls" "$FAKE/launched"; mkdir -p "$FAKE/r"; }
set_runs() { # repo status body
  printf '%s\n' "$3" >"$FAKE/r/$(tr '/?&=' '____' <<<"repos/$1/actions/runs?status=$2&per_page=100")"
}
set_jobs() { # repo run body [suffix]
  printf '%s\n' "$3" >"$FAKE/r/$(tr '/?&=' '____' <<<"repos/$1/actions/runs/$2/attempts/1/jobs?per_page=100")${4:-}"
}
no_runs() { for st in queued in_progress pending waiting; do set_runs "$1" "$st" '{"total_count": 0, "workflow_runs": []}'; done; }
poll() { GH_TOKEN=x ./dispatch.sh poll o/r jit jit-macos-sdk; }

# --- selection ------------------------------------------------------------------
reset; no_runs o/r
set_runs o/r pending "$(runs pending 11)"
set_jobs o/r 11 "$(jobs queued jit-11-1)"
[[ $(poll) == "11 1 $(sha 11) jit" ]] || fail "pending run with a queued job not selected"
echo "pending run with a queued job: selected"

reset; no_runs o/r
set_runs o/r queued "$(runs queued 21 22 23)"
set_runs o/r waiting "$(runs waiting 24)"
set_jobs o/r 21 "$(jobs queued jit-macos-sdk-21-1)"
set_jobs o/r 22 "$(jobs queued other-22-1)"                 # not our label
set_jobs o/r 23 "$(jobs in_progress jit-23-1)"              # already running
set_jobs o/r 24 "$(jobs waiting jit-24-1)"                  # waiting for approval
[[ $(poll) == "21 1 $(sha 21) jit-macos-sdk" ]] || fail "selection by job status/label wrong: $(poll)"
echo "selection by queued job and label, not run status"

reset; no_runs o/r
set_runs o/r queued "$(runs queued 31)"
set_runs o/r in_progress "$(runs in_progress 31)"           # moved between the two calls
set_runs o/r pending "$(runs pending 31)"
set_jobs o/r 31 "$(jobs queued jit-31-1)"
[[ $(poll) == "31 1 $(sha 31) jit" ]] || fail "a run listed under two statuses is selected twice: $(poll)"
echo "a run listed under several statuses: selected once"

# --- failed and malformed responses: no output, exit 1 ----------------------------
bad() { # description: the poll must fail and print nothing
  local out code=0
  out=$(poll 2>"$tmp/err") || code=$?
  ((code != 0)) || fail "$1: poll succeeded"
  [[ -z $out ]] || fail "$1: printed runs on failure: $out"
  [[ -s $tmp/err ]] || fail "$1: no reason on stderr"
}
good_queued() {
  reset; no_runs o/r
  set_runs o/r queued "$(runs queued 41)"
  set_jobs o/r 41 "$(jobs queued jit-41-1)"
}
good_queued; set_runs o/r pending $'HTTP 504\nWe could not respond to your request in time.'
bad "HTTP 504 on one status"
good_queued; set_runs o/r waiting 'no healthy upstream'
bad "non-JSON body"
good_queued; set_runs o/r pending 'null'
bad "null body"
good_queued; set_runs o/r in_progress '{"workflow_runs": [{"id": null, "run_attempt": 1, "head_sha": "x"}]}'
bad "malformed run entry"
good_queued; set_jobs o/r 41 $'HTTP 502\nServer Error'
bad "HTTP 502 on the jobs call"
good_queued; set_jobs o/r 41 '{"jobs": null}'
bad "jobs: null"
echo "failed or malformed responses: poll fails, selects nothing"

# --- the loop: backoff, recovery, one launch ------------------------------------------
# o/r fails twice (HTTP 504, then a non-JSON body) and then has one queued run;
# o/s always answers. Expected with --interval 1 --cycles 8: o/r is polled in
# cycles 1, 3 (after 2 intervals), 7 (after 4) and 8; o/s in every cycle; one
# launch for o/r, none after its job left the queue.
reset; no_runs o/r; no_runs o/s
set_runs o/r queued "$(runs queued 51)"
printf 'HTTP 504\nWe could not respond to your request in time.\n' >"$FAKE/r/repos_o_r_actions_runs_status_queued_per_page_100.1"
printf 'no healthy upstream\n' >"$FAKE/r/repos_o_r_actions_runs_status_queued_per_page_100.2"
set_jobs o/r 51 "$(jobs queued jit-51-1)"
set_jobs o/r 51 "$(jobs completed jit-51-1)" .after-launch
mkdir -p "$tmp/d" "$tmp/app" "$tmp/tok"
cp dispatch.sh "$tmp/d/"
cat >"$tmp/d/launch.sh" <<'L'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/launches"; touch "$FAKE/launched"
L
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/kubectl"
chmod +x "$tmp/d/launch.sh" "$tmp/bin/kubectl"
for r in o_r o_s; do printf '%s\ntok\n' $(($(date +%s) + 3600)) >"$tmp/tok/gh-token-$r"; done
cat >"$tmp/repos.yaml" <<'YAML'
repos:
  o/r: {label_prefix: jit, workflows: [.github/workflows/ci.yml]}
  o/s: {label_prefix: jit, workflows: [.github/workflows/ci.yml]}
YAML
code=0
TMPDIR=$tmp/tok HOSTNAME=test "$tmp/d/dispatch.sh" --executors examples/executors.yaml --executor vm-node \
  --allowlist "$tmp/repos.yaml" --app "$tmp/app" --interval 1 --cycles 8 >"$tmp/log" 2>&1 || code=$?
((code == 0)) || { cat "$tmp/log" >&2; fail "loop exited $code"; }
calls() { grep -cxF "repos_$1_actions_runs_status_queued_per_page_100" "$FAKE/calls" || true; }
[[ $(calls o_r) == 4 ]] || { cat "$tmp/log" >&2; fail "o/r polled $(calls o_r) times, expected 4 (backoff)"; }
[[ $(calls o_s) == 8 ]] || fail "o/s polled $(calls o_s) times, expected 8 (one repo's failures held it back)"
grep -q 'o/r: GitHub poll failed, next try in 2s: .*HTTP 504' "$tmp/log" || fail "504 not logged with its reason"
grep -q 'o/r: GitHub poll failed, next try in 4s: ' "$tmp/log" || fail "second failure not backed off"
grep -q 'o/r: GitHub poll recovered after 2 failed polls' "$tmp/log" || fail "recovery not logged"
[[ $(wc -l <"$FAKE/launches") -eq 1 ]] || fail "expected one launch, got $(wc -l <"$FAKE/launches")"
grep -q -- "--label-prefix jit --repo o/r --run-id 51 --sha $(sha 51)" "$FAKE/launches" || fail "wrong launch: $(cat "$FAKE/launches")"
echo "loop: failed polls logged and backed off, other repos unaffected, one launch after recovery"

# An allowlist that cannot be read skips the poll; the loop keeps going.
reset; : >"$FAKE/launches"
printf 'repos: [unterminated\n' >"$tmp/bad.yaml"
code=0
TMPDIR=$tmp/tok HOSTNAME=test "$tmp/d/dispatch.sh" --executors examples/executors.yaml --executor vm-node \
  --allowlist "$tmp/bad.yaml" --app "$tmp/app" --interval 1 --cycles 2 >"$tmp/log" 2>&1 || code=$?
((code == 0)) || { cat "$tmp/log" >&2; fail "loop exited $code on an unreadable allowlist"; }
[[ $(grep -c 'allowlist unreadable' "$tmp/log") == 2 ]] || fail "unreadable allowlist not logged per poll"
echo "loop: unreadable allowlist logged, loop continues"
