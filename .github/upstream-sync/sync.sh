#!/usr/bin/env bash
# Upstream sync without regressions.
#
# For every branch listed in config.sh, bring in the newest upstream commit
# that (1) merges without conflicts, (2) passes test_cmd, (3) passes the
# optional consumer_check (e.g. Pangolin built against this fork) and
# (4) does not make any metric worse than METRIC_TOLERANCE percent.
# Upstream commits that break one of these are held back and reported.
#
# Nothing is ever rebased or force-pushed: updates land as merge commits, so
# every commit that someone pinned (e.g. a Cargo `rev = ...`) stays reachable.
#
# Usage: sync.sh            (run from the repository root, in CI)
#        DRY_RUN=1 sync.sh  (test everything, push nothing)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="$(git rev-parse --show-toplevel)"
cd "$WS"

# ---- defaults, overridable in config.sh -----------------------------------
UPSTREAM_URL=""
MIRROR_BRANCH=""          # default branch of the fork (holds this workflow)
MIRROR_UPSTREAM=""        # upstream branch the default branch follows
BRANCHES=()               # "fork-branch:upstream-branch"
MAX_TRIES=4               # build+test attempts per branch per run
METRICS=()                # names; each needs a metric_<name> function
METRIC_TOLERANCE=5        # percent; lower values are better
METRIC_RUNS=3             # each metric is measured this many times (min wins)
test_cmd() { echo "test_cmd not configured" >&2; return 1; }
consumer_check() { return 0; }
metrics_prepare() { return 0; }
# shellcheck source=/dev/null
source "$HERE/config.sh"
# ---------------------------------------------------------------------------

DRY_RUN="${DRY_RUN:-0}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stderr}"
LOGDIR="${RUNNER_TEMP:-/tmp}/upstream-sync-logs"
mkdir -p "$LOGDIR"
HELD=()
UPDATED=()

say() { echo "::group::$*" >&2 2>/dev/null || true; echo "== $*" >&2; }
endgroup() { echo "::endgroup::" >&2; }
note() { echo "$*" >>"$SUMMARY"; }

git config user.name  "${SYNC_GIT_NAME:-upstream-sync[bot]}"
git config user.email "${SYNC_GIT_EMAIL:-upstream-sync@users.noreply.github.com}"

if ! git remote get-url upstream >/dev/null 2>&1; then
  git remote add upstream "$UPSTREAM_URL"
fi
fetch_refs=()
[[ -n "$MIRROR_UPSTREAM" ]] && fetch_refs+=("$MIRROR_UPSTREAM")
for spec in "${BRANCHES[@]}"; do fetch_refs+=("${spec#*:}"); done
mapfile -t fetch_refs < <(printf '%s\n' "${fetch_refs[@]}" | sort -u)
for r in "${fetch_refs[@]}"; do
  git fetch --no-tags ${FETCH_FILTER:+--filter=$FETCH_FILTER} upstream "+refs/heads/$r:refs/remotes/upstream/$r"
done

# Runs a config function in a fresh bash with errexit on: inside `if` or `||`
# bash ignores `set -e`, which would let a failing first command pass.
export WS
run_gate() { # $1 = function, $2 = log file
  bash -eo pipefail -c 'source "$0"; "$1"' "$HERE/config.sh" "$1" >>"$2" 2>&1
}

is_ancestor() { git merge-base --is-ancestor "$1" "$2"; }
short() { git rev-parse --short=10 "$1"; }
subject() { git log -1 --format=%s "$1"; }

push_branch() { # $1 = branch, pushes HEAD with a lease on the old tip
  local br="$1" old="$2"
  if [[ "$DRY_RUN" == 1 ]]; then echo "DRY_RUN: would push $(short HEAD) to $br" >&2; return 0; fi
  git push --force-with-lease="refs/heads/$br:$old" origin "HEAD:refs/heads/$br"
}

# ---- metrics --------------------------------------------------------------
measure() { # $1 = metric name -> prints the best (lowest) of METRIC_RUNS runs
  local best="" v i
  for ((i = 0; i < METRIC_RUNS; i++)); do
    v="$("metric_$1" | tail -n1)"
    [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "metric $1 printed '$v'" >&2; return 1; }
    if [[ -z "$best" ]] || awk -v a="$v" -v b="$best" 'BEGIN{exit !(a<b)}'; then best="$v"; fi
  done
  echo "$best"
}

declare -A BASELINE
collect_baseline() {
  BASELINE=()
  ((${#METRICS[@]})) || return 0
  run_gate metrics_prepare "$LOGDIR/metrics.log" || return 1
  local m
  for m in "${METRICS[@]}"; do BASELINE[$m]="$(measure "$m")" || return 1; done
}

# Per-metric settings: METRIC_TOLERANCE_<name> (percent) and
# METRIC_MIN_DELTA_<name> (absolute; smaller differences count as noise).
tol_of()   { local v="METRIC_TOLERANCE_$1"; echo "${!v:-$METRIC_TOLERANCE}"; }
delta_of() { local v="METRIC_MIN_DELTA_$1"; echo "${!v:-0}"; }
worse() { # $1 value $2 baseline $3 tolerance% $4 min delta
  awk -v v="$1" -v b="$2" -v t="$3" -v d="$4" 'BEGIN{exit !(v > b*(1+t/100.0) && v-b > d)}'
}

# returns 0 if no metric got worse; writes the reason to $REASON otherwise.
# A metric that looks worse is measured again (twice as many runs) and only
# counts as a regression if it is still worse, to filter out runner noise.
compare_metrics() {
  ((${#METRICS[@]})) || return 0
  run_gate metrics_prepare "$LOGDIR/metrics.log" || { REASON="metrics_prepare failed"; return 1; }
  local m v b t d
  for m in "${METRICS[@]}"; do
    v="$(measure "$m")" || { REASON="metric $m failed to run"; return 1; }
    b="${BASELINE[$m]}"; t="$(tol_of "$m")"; d="$(delta_of "$m")"
    echo "metric $m: base=$b candidate=$v" >&2
    if worse "$v" "$b" "$t" "$d"; then
      v="$(METRIC_RUNS=$((METRIC_RUNS * 2)) measure "$m")" || { REASON="metric $m failed to run"; return 1; }
      echo "metric $m: re-measured candidate=$v" >&2
      if worse "$v" "$b" "$t" "$d"; then
        REASON="metric $m got worse: $b -> $v (tolerance ${t}%)"
        return 1
      fi
    fi
  done
}

# ---- one candidate --------------------------------------------------------
# Merges upstream commit $2 into base $1 and runs every gate.
# 0 = good, 1 = gate failed, 2 = merge conflict. Reason in $REASON.
REASON=""
try_candidate() {
  local base="$1" cand="$2" log
  log="$LOGDIR/$(short "$cand").log"
  git reset -q --hard "$base"
  git clean -qfdx -e target/
  if ! git merge -q --no-edit --no-ff -m "Merge upstream $(short "$cand") (upstream-sync)" "$cand" >"$log" 2>&1; then
    REASON="merge conflict in: $(git diff --name-only --diff-filter=U | head -5 | tr '\n' ' ')"
    git merge --abort || git reset -q --hard "$base"
    return 2
  fi
  if ! run_gate test_cmd "$log"; then
    REASON="tests failed (last lines: $(tail -n 3 "$log" | tr '\n' ' ' | cut -c1-300))"
    return 1
  fi
  if ! run_gate consumer_check "$log"; then
    REASON="consumer check failed (last lines: $(tail -n 3 "$log" | tr '\n' ' ' | cut -c1-300))"
    return 1
  fi
  if ! compare_metrics 2>>"$log"; then
    return 1
  fi
  return 0
}

# ---- one branch -----------------------------------------------------------
sync_branch() {
  local br="$1" up="$2" gated="$3"
  local target="refs/remotes/upstream/$up"
  say "branch $br <- upstream/$up"
  export SYNC_BRANCH="$br"   # config functions can tell which branch is tested
  git fetch --no-tags origin "+refs/heads/$br:refs/remotes/origin/$br"
  local base
  base="$(git rev-parse "refs/remotes/origin/$br")"
  git checkout -q -B "$br" "$base"

  if is_ancestor "$target" HEAD; then
    note "- \`$br\`: already contains upstream/$up ($(short "$target"))"
    endgroup; return 0
  fi

  # Not gated (the default branch, which only adds this workflow): plain merge.
  if [[ "$gated" == 0 ]]; then
    if git merge -q --no-edit -m "Merge upstream/$up (upstream-sync)" "$target"; then
      push_branch "$br" "$base"
      UPDATED+=("$br -> upstream/$up $(short "$target")")
      note "- \`$br\`: merged upstream/$up up to $(short "$target")"
    else
      git merge --abort || true
      HELD+=("$br: merge conflict with upstream/$up")
      note "- \`$br\`: **held back**, merge conflict with upstream/$up"
    fi
    endgroup; return 0
  fi

  # Upstream commits not yet in the branch, oldest first, first-parent only
  # (so every candidate is a commit upstream's own main branch was at).
  local cands=()
  mapfile -t cands < <(git rev-list --first-parent --reverse "$base..$target")
  local n=${#cands[@]}
  echo "$n upstream commits to consider" >&2

  # Baseline: the branch as it is now must pass, otherwise nothing can be judged.
  git reset -q --hard "$base"
  if ! run_gate test_cmd "$LOGDIR/base-$br.log"; then
    HELD+=("$br: tests already fail on the branch as it is, nothing merged")
    note "- \`$br\`: **held back**, tests fail on the current branch tip $(short "$base") before any merge"
    endgroup; return 0
  fi
  if ! collect_baseline; then
    HELD+=("$br: metrics cannot be measured on the branch as it is, nothing merged")
    note "- \`$br\`: **held back**, metrics fail on the current branch tip $(short "$base")"
    endgroup; return 0
  fi

  # Try the newest first; on failure binary-search for the newest good one.
  # good = index known to pass (-1 = the branch itself), bad = known to fail.
  local tries=0 good=-1 bad=$n rc mid first_bad_reason=""
  local probe=$((n - 1))
  while ((good + 1 < bad && tries < MAX_TRIES)); do
    tries=$((tries + 1))
    echo "try $tries: upstream $(short "${cands[$probe]}") ($((probe + 1))/$n)" >&2
    set +e; try_candidate "$base" "${cands[$probe]}"; rc=$?; set -e
    if ((rc == 0)); then
      good=$probe
    else
      bad=$probe
      first_bad_reason="$REASON"
      echo "  rejected: $REASON" >&2
    fi
    probe=$(((good + bad) / 2))
  done

  if ((good >= 0)); then
    git reset -q --hard "$base"
    git clean -qfdx -e target/
    git merge -q --no-edit --no-ff -m "Merge upstream $(short "${cands[$good]}") (upstream-sync)

Tested by upstream-sync: tests, consumer check and metrics passed." "${cands[$good]}"
    push_branch "$br" "$base"
    UPDATED+=("$br -> $(short "${cands[$good]}")")
    note "- \`$br\`: merged upstream up to $(short "${cands[$good]}") \"$(subject "${cands[$good]}")\" ($((good + 1))/$n new upstream commits)"
  fi
  if ((good < n - 1)); then
    local what="upstream/$up $(short "$target")"
    ((bad < n)) && what="upstream $(short "${cands[$bad]}") \"$(subject "${cands[$bad]}")\""
    HELD+=("$br: stopped before $what: ${first_bad_reason:-not reached within MAX_TRIES}")
    note "- \`$br\`: **held back** at $what. Reason: ${first_bad_reason:-not reached within $MAX_TRIES tries, will continue next run}"
  fi
  endgroup
}

note "## Upstream sync from $UPSTREAM_URL"
if [[ -n "$MIRROR_BRANCH" ]]; then sync_branch "$MIRROR_BRANCH" "$MIRROR_UPSTREAM" 0; fi
for spec in "${BRANCHES[@]}"; do sync_branch "${spec%%:*}" "${spec#*:}" 1; done

if [[ -n "$MIRROR_BRANCH" ]]; then git checkout -q "$MIRROR_BRANCH"; fi
note ""
note "Updated: ${#UPDATED[@]}, held back: ${#HELD[@]}"
if ((${#HELD[@]})); then
  printf '%s\n' "${HELD[@]}" >&2
  # Fail the run so GitHub notifies about the held-back update.
  exit 1
fi
