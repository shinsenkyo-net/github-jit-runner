#!/usr/bin/env bash
# Poll GitHub and run launch.sh for every queued job that asks for this executor.
#
#   ./dispatch.sh --executors EXECUTORS.yaml --allowlist REPOS.yaml --executor NAME \
#     --app DIR [--template-dir DIR] [--interval 20] [--cycles N]
#   ./dispatch.sh token OWNER/NAME   # print a token (launch.sh: GH_TOKEN_COMMAND=dispatch.sh)
#   GH_TOKEN=... ./dispatch.sh poll OWNER/NAME PREFIX...   # what one poll would launch
#
# DIR holds a GitHub App's credentials: DIR/app-id and DIR/private-key. The App
# needs repository permissions Administration read/write (runner registration)
# and Actions read, and must be installed on the allowlisted repositories. Every
# GitHub call uses a one-hour installation token limited to one repository and
# those two permissions, cached in $TMPDIR until 15 minutes before it expires.
#
# A job is picked up when it is queued with the label <prefix>-<run_id>-<attempt>
# in an allowlisted repository (whatever the run's status: queued, in_progress,
# pending or waiting), where <prefix> is the repository's label_prefix
# (default jit; the executor's template) or one of its `variants` prefixes (that
# image variant's template). --template-dir DIR finds the templates by file name
# in DIR (a mounted ConfigMap). launch.sh then applies every check (private repo,
# same-repo head, allowlisted workflow, SHA). One run at a time. A failed launch is
# retried on later polls while its job is still queued, at most 3 times per
# run/attempt. A lock left by an earlier launch of this dispatcher (crash, kill)
# is cleared at start and after failures, once that launch's Job is gone. A failed
# or malformed GitHub response is logged and launches nothing; that repository is
# then polled less often (every 2, 4, then 8 intervals) until a poll succeeds.
# Outbound polling only; nothing listens. Needs bash, curl, gh, kubectl, jq, yq, openssl.
set -euo pipefail
umask 077

die() { echo "dispatch: $*" >&2; exit 1; }
log() { echo "$(date -u +%FT%TZ) $*"; }

# --- GitHub App installation tokens ------------------------------------------

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

app_call() { # method path [json-body]; authenticated as the App (JWT)
  local now h p jwt body=()
  now=$(date +%s)
  h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  p=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) \
    "$(<"$GITHUB_APP_DIR/app-id")" | b64url)
  jwt="$h.$p.$(printf '%s.%s' "$h" "$p" |
    openssl dgst -sha256 -binary -sign "$GITHUB_APP_DIR/private-key" | b64url)"
  [[ -z ${3:-} ]] || body=(--data "$3")
  # The JWT reaches curl on stdin, never in argv.
  printf 'Authorization: Bearer %s\n' "$jwt" |
    curl -fsS --max-time 20 -X "$1" -H @- -H 'Accept: application/vnd.github+json' \
      ${body[@]+"${body[@]}"} "https://api.github.com$2"
}

token() { # owner/name: print an installation token for that one repository
  local cache=${TMPDIR:-/tmp}/gh-token-${1//\//_} inst body
  if [[ -s $cache ]] && (($(head -n1 "$cache") > $(date +%s) + 900)); then
    sed -n 2p "$cache"
    return
  fi
  # Explicit returns: callers use $(token ...) in conditions, where set -e is off.
  inst=$(app_call GET "/repos/$1/installation" | jq -er .id) || return 1
  body=$(jq -cn --arg r "${1#*/}" \
    '{repositories: [$r], permissions: {administration: "write", actions: "read"}}') || return 1
  app_call POST "/app/installations/$inst/access_tokens" "$body" |
    jq -er '(.expires_at | fromdateiso8601), .token' >"$cache.tmp" || return 1
  mv "$cache.tmp" "$cache" || return 1
  sed -n 2p "$cache"
}

if [[ ${1:-} == token ]]; then
  [[ -n ${GITHUB_APP_DIR:-} && ${2:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    die "usage: GITHUB_APP_DIR=DIR dispatch.sh token OWNER/NAME"
  token "$2"
  exit
fi

# --- polling -------------------------------------------------------------------

# Run statuses whose jobs may still need a runner. A run can sit in `pending` (after
# a concurrency-group cancel, for example) while its jobs are queued, so the run
# status only narrows the search; the job status decides.
RUN_STATUSES="queued in_progress pending waiting"

# Prints "<run_id> <attempt> <sha> <prefix>" for runs of $repo with a queued job
# labelled with one of the prefixes (one line per prefix found). Any failed or
# malformed GitHub response fails the whole poll (exit 1, reason on stderr) and
# prints nothing, so a partial answer never launches anything.
queued_runs() { # repo prefix...
  local repo=$1 runs status id attempt sha labels out=
  shift
  runs=$(for status in $RUN_STATUSES; do
    gh api --paginate "repos/$repo/actions/runs?status=$status&per_page=100" \
      --jq '.workflow_runs[] | "\(.id) \(.run_attempt) \(.head_sha)"' || exit 1
  done) || { echo "listing runs failed" >&2; return 1; }
  # A run that changed status between two calls is listed twice: keep one line
  # per run, its newest attempt.
  runs=$(sort -k1,1n -k2,2nr <<<"$runs" | awk 'NF && !seen[$1]++')
  while read -r id attempt sha; do
    [[ -n $id ]] || continue
    if ! [[ $id =~ ^[0-9]+$ && $attempt =~ ^[0-9]+$ && $sha =~ ^[0-9a-f]{40}$ ]]; then
      echo "malformed run entry: ${id:0:40} ${attempt:0:20} ${sha:0:60}" >&2
      return 1
    fi
    labels=$(gh api "repos/$repo/actions/runs/$id/attempts/$attempt/jobs?per_page=100" \
      --jq '.jobs[] | select(.status == "queued") | .labels[]') ||
      { echo "listing jobs of run $id/$attempt failed" >&2; return 1; }
    for prefix in "$@"; do
      if grep -qxF "$prefix-$id-$attempt" <<<"$labels"; then
        out+="$id $attempt $sha $prefix"$'\n'
      fi
    done
  done <<<"$runs"
  printf '%s' "$out"
}

# Per-repository backoff after failed polls: after the Nth failure in a row the
# repository is next polled 2^N intervals later, at most 8. One line per
# repository: "repo failures next_cycle".
backoff_skip() { # repo cycle: true while the repository is backing off
  awk -v r="$1" -v c="$2" '$1 == r && c < $3 {f = 1} END {exit !f}' "$backoff"
}
backoff_fail() { # repo cycle: prints how many intervals until its next poll
  local n gap
  n=$(awk -v r="$1" '$1 == r {print $2}' "$backoff")
  n=$((${n:-0} + 1))
  gap=$((n >= 3 ? 8 : 1 << n))
  { awk -v r="$1" '$1 != r' "$backoff"; echo "$1 $n $(($2 + gap))"; } >"$backoff.tmp"
  mv "$backoff.tmp" "$backoff"
  echo "$gap"
}
backoff_clear() { # repo: prints the number of failures it recovers from (empty if none)
  awk -v r="$1" '$1 == r {print $2}' "$backoff"
  awk -v r="$1" '$1 != r' "$backoff" >"$backoff.tmp"
  mv "$backoff.tmp" "$backoff"
}

# One line of stderr for the log: first 300 characters, newlines folded.
reason() { tr -s '\n\r\t' '   ' <"$1" | cut -c1-300; }

# Poll mode for tests and debugging: print what the dispatcher would launch.
if [[ ${1:-} == poll ]]; then
  [[ ${2:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $# -ge 3 ]] ||
    die "usage: GH_TOKEN=... dispatch.sh poll OWNER/NAME PREFIX..."
  shift
  queued_runs "$@"
  exit
fi

# --- dispatcher ----------------------------------------------------------------

here=$(cd "$(dirname "$0")" && pwd)
EXECUTORS= ALLOWLIST= EXECUTOR= APP= TEMPLATE_DIR= INTERVAL=20 CYCLES=0
while (($#)); do
  case $1 in
    --executors) EXECUTORS=$2 ;; --allowlist) ALLOWLIST=$2 ;; --executor) EXECUTOR=$2 ;;
    --app) APP=$2 ;; --template-dir) TEMPLATE_DIR=$2 ;; --interval) INTERVAL=$2 ;;
    --cycles) CYCLES=$2 ;;   # stop after N polls (tests); 0 = forever
    *) die "unknown argument: $1" ;;
  esac
  shift 2
done
[[ -n $EXECUTORS && -n $ALLOWLIST && -n $EXECUTOR && -n $APP ]] ||
  die "needs --executors --allowlist --executor --app DIR"
[[ $INTERVAL =~ ^[1-9][0-9]*$ ]] || die "--interval must be positive"
[[ $CYCLES =~ ^[0-9]+$ ]] || die "--cycles must be a number"
export GITHUB_APP_DIR=$APP
export GITHUB_JIT_HOLDER="dispatcher/${HOSTNAME:-$(hostname)}"
NS=$(yq -r ".executors[\"$EXECUTOR\"].namespace" "$EXECUTORS")
[[ -n $NS && $NS != null ]] || die "executor $EXECUTOR has no namespace"
# kubectl drops its in-cluster config once any flag (launch.sh: --request-timeout)
# is set, so point it at the service account explicitly. The token stays in its file.
sa=/var/run/secrets/kubernetes.io/serviceaccount
if [[ -z ${KUBECONFIG:-} && -n ${KUBERNETES_SERVICE_HOST:-} && -r $sa/token ]]; then
  host=$KUBERNETES_SERVICE_HOST
  [[ $host != *:* ]] || host="[$host]"   # IPv6 needs brackets in a URL
  export KUBECONFIG=${TMPDIR:-/tmp}/kubeconfig
  cat >"$KUBECONFIG" <<EOF
apiVersion: v1
kind: Config
clusters: [{name: in-cluster, cluster: {server: "https://$host:$KUBERNETES_SERVICE_PORT", certificate-authority: $sa/ca.crt}}]
users: [{name: sa, user: {tokenFile: $sa/token}}]
contexts: [{name: in-cluster, context: {cluster: in-cluster, user: sa}}]
current-context: in-cluster
EOF
fi
template=()
[[ -z $TEMPLATE_DIR ]] || template=(--template-dir "$TEMPLATE_DIR")

seen=$(mktemp)         # repos already reported as having no token
fails=$(mktemp)        # one line per failed launch: owner/name/run/attempt
backoff=$(mktemp)      # repositories whose polls are failing (backoff_*)
err=$(mktemp)          # stderr of the last poll, for the log
child=
# As PID 1 bash ignores SIGTERM unless trapped: pass it on so launch.sh cleans up.
trap '[[ -z $child ]] || { kill -TERM "$child" 2>/dev/null; wait "$child" || true; }; exit 143' TERM INT
trap 'rm -f "$seen" "$fails" "$backoff" "$backoff.tmp" "$err"' EXIT
once() { grep -qxF "$1" "$seen" && return 1; echo "$1" >>"$seen"; }

kd() { kubectl --request-timeout=20s "$@"; }

# A lock held by this dispatcher (an earlier process, or a launch.sh that could not
# confirm its cleanup): delete that launch's Job and pods, then the lock by UID.
# Called only while no launch is running. Locks of manual launches are left alone.
clear_stale_lock() {
  local lock holder owner uid pods
  lock=$(kd get configmap github-jit-lock -n "$NS" -o json --ignore-not-found) || return 1
  [[ -n $lock ]] || return 0
  holder=$(jq -r '.data.holder // "unknown"' <<<"$lock")
  if [[ $holder != dispatcher/* ]]; then
    log "lock held by $holder; leaving it"
    return 1
  fi
  owner=$(jq -r .data.owner <<<"$lock")
  uid=$(jq -r .metadata.uid <<<"$lock")
  kd delete jobs -n "$NS" -l "github-jit/owner=$owner" --cascade=foreground --wait --timeout=150s >/dev/null || return 1
  pods=$(kd get pods -n "$NS" -l "github-jit/owner=$owner" -o name) || return 1
  [[ -z $pods ]] || kd wait --for=delete $pods -n "$NS" --timeout=150s >/dev/null || return 1
  jq -n --arg uid "$uid" '{apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid: $uid}}' |
    kd delete --raw "/api/v1/namespaces/$NS/configmaps/github-jit-lock" -f - >/dev/null || return 1
  log "cleared a stale lock (run $(jq -r .data.run <<<"$lock"), holder $holder)"
}

log "dispatching for executor $EXECUTOR every ${INTERVAL}s"
clear_stale_lock || true
cycle=0
while ((CYCLES == 0 || cycle < CYCLES)); do
  cycle=$((cycle + 1))
  # The allowlist is a mounted ConfigMap that can change under us: an unreadable
  # copy skips this poll instead of ending the loop.
  if ! repos=$(yq -r '.repos | keys | .[]' "$ALLOWLIST" 2>"$err"); then
    log "allowlist unreadable, skipping this poll: $(reason "$err")"
    repos=
  fi
  for repo in $repos; do
    backoff_skip "$repo" "$cycle" && continue
    if ! prefixes=$(yq -r ".repos[\"$repo\"] | [.label_prefix // \"jit\"] + ((.variants // {}) | keys) | .[]" "$ALLOWLIST" 2>"$err"); then
      log "$repo: allowlist entry unreadable, skipping: $(reason "$err")"
      continue
    fi
    if ! GH_TOKEN=$(token "$repo" 2>/dev/null); then
      if once "no-token/$repo"; then log "$repo: no App token (App not installed there, or not ready)"; fi
      continue
    fi
    export GH_TOKEN
    # shellcheck disable=SC2086 # prefixes are [a-z0-9-] (launch.sh checks)
    if ! found=$(queued_runs "$repo" $prefixes 2>"$err"); then
      gap=$(backoff_fail "$repo" "$cycle")
      log "$repo: GitHub poll failed, next try in $((gap * INTERVAL))s: $(reason "$err")"
      continue
    fi
    recovered=$(backoff_clear "$repo")
    [[ -z $recovered ]] || log "$repo: GitHub poll recovered after $recovered failed polls"
    while read -r id attempt sha prefix; do
      [[ -n $id ]] || continue
      key=$repo/$id/$attempt/$prefix
      tries=$(grep -cxF "$key" "$fails" || true)
      ((tries < 3)) || continue
      log "$repo run $id/$attempt ($sha, $prefix): launching"
      GH_TOKEN_COMMAND=$here/dispatch.sh \
        "$here/launch.sh" run --executors "$EXECUTORS" --allowlist "$ALLOWLIST" \
          --executor "$EXECUTOR" ${template[@]+"${template[@]}"} --label-prefix "$prefix" \
          --repo "$repo" --run-id "$id" --sha "$sha" </dev/null &
      child=$!
      code=0; wait "$child" || code=$?
      child=
      log "$repo run $id/$attempt: launch exited $code"
      if ((code != 0)); then
        echo "$key" >>"$fails"
        clear_stale_lock || true
        ((tries < 2)) || log "$repo run $id/$attempt: gave up after 3 launches; re-run it in GitHub"
      fi
    done <<<"$found"
  done
  unset GH_TOKEN
  ((CYCLES == 0 || cycle < CYCLES)) || break
  sleep "$INTERVAL" &
  wait $! || true
done
