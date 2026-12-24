# upstream-sync config for GNP50/regalloc2
UPSTREAM_URL=https://github.com/bytecodealliance/regalloc2
MIRROR_BRANCH=main
MIRROR_UPSTREAM=main
# `pangolin` is the branch Pangolin uses (main + Pierluigi's work).
BRANCHES=(pangolin:main merge-requirement-cache:main)
MAX_TRIES=4

test_cmd() {
  cargo test --all --all-features
}

PANGOLIN_FORK_URL=https://github.com/GNP50/regalloc2
PANGOLIN_CHECK_CRATE=regalloc2
PANGOLIN_TEST_ARGS="-p pangolin-jit"
pangolin_point_at_checkout() {
  # Pangolin patches crates.io's regalloc2 with a rev of this fork: use the checkout instead.
  sed -i -E "s#^regalloc2 = \{ *git = \"https://github.com/GNP50/regalloc2\"[^}]*\}#regalloc2 = { path = \"$WS\" }#" Cargo.toml
  grep -q "^regalloc2 = { path = \"$WS\" }" Cargo.toml || { echo "could not patch Pangolin's regalloc2 (Cargo.toml changed?)"; return 1; }
}

# ---- Pangolin check ---------------------------------------------------------
# Pangolin (depugscompany/pangolin) uses the `pangolin` branch of this fork.
# On that branch, an upstream update goes in only if Pangolin still builds and
# passes its tests with it. Needs the PANGOLIN_TOKEN secret (Contents: read on
# depugscompany/pangolin); skipped without it, and skipped while Pangolin's
# default branch does not use this fork yet.
PANGOLIN_DIR="${RUNNER_TEMP:-/tmp}/pangolin"
consumer_check() {
  [[ "${SYNC_BRANCH:-}" == pangolin ]] || return 0
  if [[ ! -d "$PANGOLIN_DIR/.git" ]]; then
    [[ -n "${PANGOLIN_TOKEN:-}" ]] || { echo "PANGOLIN_TOKEN not set, Pangolin check skipped"; return 0; }
    git clone -q --depth 1 "https://x-access-token:${PANGOLIN_TOKEN}@github.com/depugscompany/pangolin" "$PANGOLIN_DIR"
  fi
  cd "$PANGOLIN_DIR"
  git checkout -q -- . && rm -f Cargo.lock.orig
  grep -rqs --include=Cargo.toml "$PANGOLIN_FORK_URL" . || { echo "Pangolin does not use $PANGOLIN_FORK_URL yet, check skipped"; return 0; }
  pangolin_point_at_checkout
  # Separate target dir inside ours, so the CI cache keeps it between runs.
  export CARGO_TARGET_DIR="$WS/target/consumer-pangolin"
  cargo update --workspace
  # The fork must really be the checkout under test, not a pinned rev.
  if grep -A2 '^name = "'"$PANGOLIN_CHECK_CRATE"'"' Cargo.lock | grep -q '^source = '; then
    echo "Pangolin still resolves $PANGOLIN_CHECK_CRATE from a pinned source (version mismatch?):"
    grep -A2 '^name = "'"$PANGOLIN_CHECK_CRATE"'"' Cargo.lock
    return 1
  fi
  cargo test $PANGOLIN_TEST_ARGS
}
