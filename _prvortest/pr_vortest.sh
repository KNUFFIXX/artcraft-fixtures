#!/usr/bin/env bash
# pr_vortest.sh (THV-AC03, 14.10.2026) - PR pre-test for the ArtCraft apps (storytold/<app>) and the projects outside
# storytold (THV-AC10: tangency-labs/solidcraft, AdriaanBoshoff/OpenMailClient; owner from --repo or repo_default), Linux container.
# Builds <app>-cli from a pull request (cargo build --release), runs the fixture checks checks/<app>.py against
# KNUFFIXX/artcraft-fixtures/<app>/ and writes results/<app>-pr<n>-<sha7>.json + ...-draft.md (English comment
# draft with German review notes in an HTML comment on top). Posts nothing.
#
# Usage: pr_vortest.sh <app> <pr-number|main> [--head <sha>] [--repo <owner/name>] [--fixtures <dir>] [--issue <n>]...
#                      [--baseline] [--results <dir>] [--jobs <n>] [--no-fetch]
#   main              instead of a PR number: test the current main head (projects without releases, e.g. openmailclient
#                     after a fix landed on main; no baseline, result <app>-main-<sha7>)
#   --repo <o/n>      GitHub repository (default repo_default: storytold/<app>, tangency-labs/solidcraft, AdriaanBoshoff/OpenMailClient)
#   --head <sha>      test exactly this commit (from candidates.json); if the PR moved on, that is noted
#   --fixtures <dir>  artcraft-fixtures checkout (or its <app> folder) instead of the cached clone
#   --issue <n>       issue(s) the PR fixes (default: #nnnn found in the PR's commit messages)
#   --baseline        also build the merge base with main (cached per base) and run the same checks on it
#   --results <dir>   where the .json/-draft.md go (default: <script dir>/results)
#   craft-libs-mode v1 (DRACO-AC38, 23.12.2026): --repo storytold/craft-libs makes <pr-number> a craft-libs PR that is
#                     tested through <app>: current <app> main, its craft-libs pin with only the change of the PR on top
#                     (three-way merge against the merge base, no newer craft-libs main). --baseline = <app> main as it is.
#                     --issue = issue numbers of <app>. Result craft-libs.<app>-pr<n>-<sha7>. Conflicts in *.md keep the
#                     pinned text; any other conflict or a failed build ends with exit 4 and a draft marked "nicht posten".
#   --no-fetch        do not update the repo/fixture caches (offline re-run of a cached PR ref)
# Env:  PRV_HOME = cache (repos/, target/, bin/, fixtures/, work/, logs/); default ${TMPDIR:-/tmp}/prvortest
# Exit: 0 checks ran (verdicts in the JSON) | 2 usage | 3 git/fetch | 4 build failed | 5 checks did not run
# Runtime: first build of an app 8-15 min (2 cores); later PRs of the same app reuse target/<app> (2-6 min).
# Run it detached and poll the log:  nohup bash pr_vortest.sh filmcraft 1829 > <log> 2>&1 &
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRV_HOME="${PRV_HOME:-${TMPDIR:-/tmp}/prvortest}"
APPS="pdfcraft gridcraft filmcraft lightcraft wordcraft effectcraft deckcraft vectorcraft photocraft soundcraft solidcraft openmailclient"
repo_default() { case "$1" in solidcraft) echo tangency-labs/solidcraft ;; openmailclient) echo AdriaanBoshoff/OpenMailClient ;; *) echo "storytold/$1" ;; esac; }

usage() { sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }
say() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { local code="$1"; shift; say "ERROR: $*"; exit "$code"; }

[ $# -ge 2 ] || usage
APP="$1"; PR="$2"; shift 2
HEAD_ARG=""; FIXTURES=""; ISSUES=""; BASELINE=0; RESULTS="$HERE/results"; JOBS=""; FETCH=1; REPO_FULL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --head) HEAD_ARG="${2:-}"; shift 2 ;;
    --repo) REPO_FULL="${2:-}"; shift 2 ;;
    --fixtures) FIXTURES="${2:-}"; shift 2 ;;
    --issue) ISSUES="${ISSUES:+$ISSUES,}${2:-}"; shift 2 ;;
    --baseline) BASELINE=1; shift ;;
    --results) RESULTS="${2:-}"; shift 2 ;;
    --jobs) JOBS="-j ${2:-2}"; shift 2 ;;
    --no-fetch) FETCH=0; shift ;;
    -h|--help) usage ;;
    *) die 2 "unknown option $1" ;;
  esac
done
case " $APPS " in *" $APP "*) ;; *) die 2 "unknown app '$APP' (one of: $APPS)" ;; esac
[[ "$PR" =~ ^[0-9]+$ || "$PR" = main ]] || die 2 "PR number (or main) expected, got '$PR'"
[ -n "$REPO_FULL" ] || REPO_FULL="$(repo_default "$APP")"
[[ "$REPO_FULL" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 2 "--repo expects owner/name, got '$REPO_FULL'"
CHECK="$HERE/checks/$APP.py"
[ -f "$CHECK" ] || die 2 "no fixture checks for $APP yet ($CHECK missing; see README)"
for t in git cargo python3; do command -v "$t" >/dev/null || die 2 "$t not found"; done

LIBS=0
if [ "$REPO_FULL" = storytold/craft-libs ]; then
  [ "$PR" != main ] || die 2 "craft-libs needs a PR number"
  LIBS=1; REPO_FULL="$(repo_default "$APP")"
fi

mkdir -p "$PRV_HOME"/{repos,target,bin,work,logs} "$RESULTS"
REPO="$PRV_HOME/repos/$APP"
G() { git -C "$REPO" "$@"; }

# craft-libs PR: the app is built from main, the PR lives in a second repository (full clone: cargo fetches from it)
LREPO="$PRV_HOME/repos/craft-libs.git"; LIBS_REV=""; LIBS_PIN=""; LIBS_ERR=""; LIBS_NOTE=""; LIBS_AHEAD=0; APP_SHA=""
L() { git -C "$LREPO" "$@"; }
prepare_libs() {   # sets SHA, MAIN, BASE (= pin), BEHIND, COMMITS, HEAD_MOVED, LIBS_REV or LIBS_ERR
  local url=https://github.com/storytold/craft-libs mb out tree rc f line idx
  local -a bad=()
  if [ ! -d "$LREPO" ]; then
    say "clone storytold/craft-libs"
    git clone -q --bare --single-branch --no-tags "$url" "$LREPO" || die 3 "craft-libs clone failed"
  fi
  L config uploadpack.allowAnySHA1InWant true
  if [ "$FETCH" = 1 ]; then
    L fetch -q --no-tags "$url" "+HEAD:refs/prvortest/main" "+refs/pull/$PR/head:refs/prvortest/pr$PR" || die 3 "fetch of craft-libs pull/$PR/head failed"
  fi
  SHA="$(L rev-parse --verify -q "refs/prvortest/pr$PR^{commit}")" || die 3 "no ref for craft-libs PR #$PR"
  if [ -n "$HEAD_ARG" ] && [[ "$SHA" != "$HEAD_ARG"* ]]; then
    L cat-file -e "$HEAD_ARG^{commit}" 2>/dev/null || { [ "$FETCH" = 1 ] && L fetch -q --no-tags "$url" "$HEAD_ARG" 2>/dev/null; }
    if L cat-file -e "$HEAD_ARG^{commit}" 2>/dev/null; then
      HEAD_MOVED="PR head is now ${SHA:0:7}; tested ${HEAD_ARG:0:7} as requested"; SHA="$(L rev-parse "$HEAD_ARG^{commit}")"
    else HEAD_MOVED="requested ${HEAD_ARG:0:7} not found; tested the current head ${SHA:0:7}"; fi
    say "$HEAD_MOVED"
  fi
  MAIN="$(L rev-parse refs/prvortest/main)"
  APP_SHA="$(G rev-parse refs/prvortest/main)"
  # the revision most craft-libs crates of the app are pinned to
  LIBS_PIN="$(G show "$APP_SHA:Cargo.lock" | grep -oE 'storytold/craft-libs(\.git)?\?rev=[0-9a-f]{40}' | grep -oE '[0-9a-f]{40}$' | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')"
  [ -n "$LIBS_PIN" ] || die 3 "no craft-libs pin in Cargo.lock of $APP"
  L cat-file -e "$LIBS_PIN^{commit}" 2>/dev/null || L fetch -q --no-tags "$url" "$LIBS_PIN" || die 3 "craft-libs pin $LIBS_PIN not found"
  mb="$(L merge-base "$SHA" "$MAIN")" || die 3 "craft-libs PR #$PR has no merge base with main"
  BASE="$LIBS_PIN"; BEHIND="$(L rev-list --count "$mb..$MAIN")"
  LIBS_AHEAD="$(L rev-list --count "$LIBS_PIN..$mb")"   # craft-libs commits the PR builds on that the pin does not have
  COMMITS="$(L log --format='%h %s' "$mb..$SHA" -n 30)"
  [ -n "$ISSUES" ] || ISSUES="$(L log --format='%B' "$mb..$SHA" -n 30 | grep -oE "(^|[^A-Za-z0-9_.-])$APP#[0-9]{2,5}" | grep -oE '[0-9]+$' | sort -un | paste -sd, -)"
  # only the change of the PR on top of the pin
  out="$(L -c core.quotePath=false merge-tree --write-tree --name-only --no-messages --merge-base="$mb" "$LIBS_PIN" "$SHA")"; rc=$?
  tree="$(head -1 <<< "$out")"
  if [ "$rc" -eq 1 ]; then
    idx="$(mktemp -u)"
    GIT_INDEX_FILE="$idx" L read-tree "$tree"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [[ "$f" != *.md ]]; then bad+=("$f"); continue; fi
      line="$(L ls-tree "$LIBS_PIN" -- "$f" | awk '{print $1","$3}')"
      if [ -n "$line" ]; then GIT_INDEX_FILE="$idx" L update-index --add --cacheinfo "$line,$f"
      else GIT_INDEX_FILE="$idx" L update-index --force-remove -- "$f"; fi
      LIBS_NOTE="${LIBS_NOTE:+$LIBS_NOTE, }$f"
    done < <(tail -n +2 <<< "$out" | sort -u)
    tree="$(GIT_INDEX_FILE="$idx" L write-tree)"; rm -f "$idx"
    [ "${#bad[@]}" -eq 0 ] || LIBS_ERR="the PR conflicts with the craft-libs pin ${LIBS_PIN:0:7} of $APP in: ${bad[*]}"
  elif [ "$rc" -ne 0 ]; then LIBS_ERR="git merge-tree failed (rc $rc)"; fi
  [ -z "$LIBS_ERR" ] || { say "$LIBS_ERR"; return; }
  LIBS_REV="$(GIT_AUTHOR_NAME=prvortest GIT_AUTHOR_EMAIL=prvortest@localhost GIT_COMMITTER_NAME=prvortest GIT_COMMITTER_EMAIL=prvortest@localhost \
    L commit-tree "$tree" -p "$LIBS_PIN" -m "craft-libs pin + PR $PR")" || die 3 "commit-tree failed"
  L update-ref "refs/heads/prvortest/$APP-$PR" "$LIBS_REV"
  [ "$(L rev-parse "$LIBS_PIN^{tree}")" != "$tree" ] || LIBS_NOTE="${LIBS_NOTE:+$LIBS_NOTE; }PR bringt gegen den Pin keine Aenderung (schon enthalten)"
  if [ "$mb" = "$SHA" ] && ! L merge-base --is-ancestor "$SHA" "$LIBS_PIN"; then LIBS_NOTE="PR ist schon enthalten in craft-libs main, aber nicht im Pin; getestet wurde der Pin ohne den PR"; fi
}

# ---- 1. repo cache (blobless clone: full history for merge-base, file contents on demand)
if [ ! -d "$REPO/.git" ]; then
  say "clone $REPO_FULL (blobless)"
  git clone -q --filter=blob:none --no-checkout --no-tags "https://github.com/$REPO_FULL.git" "$REPO" || die 3 "clone failed"
fi
if [ "$(G rev-parse --is-shallow-repository)" = "true" ]; then   # older shallow cache: make it a blobless full-history clone
  say "unshallow $APP cache (blobless)"
  G config remote.origin.promisor true; G config remote.origin.partialclonefilter blob:none
  G fetch -q --unshallow --no-tags origin || die 3 "unshallow failed"
fi
if [ "$FETCH" = 1 ]; then
  G fetch -q --no-tags origin "+HEAD:refs/prvortest/main" || die 3 "fetch of main failed"
  [ "$PR" = main ] || [ "$LIBS" = 1 ] || G fetch -q --no-tags origin "+refs/pull/$PR/head:refs/prvortest/pr$PR" || die 3 "fetch of pull/$PR/head failed (does PR #$PR exist in $REPO_FULL?)"
fi
HEAD_MOVED=""
if [ "$LIBS" = 1 ]; then prepare_libs
elif [ "$PR" = main ]; then SHA="$(G rev-parse --verify -q "refs/prvortest/main^{commit}")" || die 3 "no ref for main"
else SHA="$(G rev-parse --verify -q "refs/prvortest/pr$PR^{commit}")" || die 3 "no ref for PR #$PR"; fi
if [ "$LIBS" = 0 ] && [ -n "$HEAD_ARG" ] && [[ "$SHA" != "$HEAD_ARG"* ]]; then
  if ! G cat-file -e "$HEAD_ARG^{commit}" 2>/dev/null; then
    [ "$FETCH" = 1 ] && G fetch -q --no-tags origin "$HEAD_ARG" 2>/dev/null
  fi
  if G cat-file -e "$HEAD_ARG^{commit}" 2>/dev/null; then
    HEAD_MOVED="PR head is now ${SHA:0:7}; tested ${HEAD_ARG:0:7} as requested"
    SHA="$(G rev-parse "$HEAD_ARG^{commit}")"
  else
    HEAD_MOVED="requested ${HEAD_ARG:0:7} not found; tested the current head ${SHA:0:7}"
  fi
  say "$HEAD_MOVED"
fi
SHA7="${SHA:0:7}"
if [ "$LIBS" = 0 ]; then
MAIN="$(G rev-parse refs/prvortest/main)"
BASE="$(G merge-base "$SHA" "$MAIN" 2>/dev/null || true)"
[ "$PR" = main ] && { BASE=""; BASELINE=0; }   # main run: no base, no baseline (THV-AC10)
BEHIND=""; [ -n "$BASE" ] && BEHIND="$(G rev-list --count "$BASE..$MAIN")"
NLOG=30; [ "$PR" = main ] && NLOG=5
COMMITS="$(G log --format='%h %s' "${BASE:+$BASE..}$SHA" -n $NLOG)"
if [ -z "$ISSUES" ] && [ "$PR" != main ]; then   # main run: issues only via --issue (THV-AC10)
  ISSUES="$(G log --format='%B' "${BASE:+$BASE..}$SHA" -n 30 | grep -oE '#[0-9]{2,5}' | tr -d '#' | sort -un | paste -sd, -)"
fi
fi
if [ "$LIBS" = 1 ]; then STEM="craft-libs.$APP-pr$PR-$SHA7"; PRLABEL="main ${APP_SHA:0:7} with craft-libs PR #$PR"
elif [ "$PR" = main ]; then STEM="$APP-main-$SHA7"; PRLABEL="main"; else STEM="$APP-pr$PR-$SHA7"; PRLABEL="PR #$PR"; fi
say "$REPO_FULL $PRLABEL head $SHA7, base ${BASE:0:7}, main ${MAIN:0:7} (+$BEHIND), issues ${ISSUES:-?}"

# ---- 2. fixtures (shallow clone of KNUFFIXX/artcraft-fixtures, refreshed per run)
if [ -n "$FIXTURES" ]; then
  FIX_ROOT="$(cd "$FIXTURES" && pwd)" || die 2 "fixtures dir $FIXTURES missing"
else
  FIX_ROOT="$PRV_HOME/fixtures"
  if [ ! -d "$FIX_ROOT/.git" ]; then
    git clone -q --depth 1 https://github.com/KNUFFIXX/artcraft-fixtures.git "$FIX_ROOT" || die 3 "fixture clone failed"
  elif [ "$FETCH" = 1 ]; then
    git -C "$FIX_ROOT" fetch -q --depth 1 origin main && git -C "$FIX_ROOT" reset -q --hard FETCH_HEAD || say "fixture update failed, using the cached copy"
  fi
fi
FIX_SHA="$(git -C "$FIX_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
FIX_DIR="$FIX_ROOT/$APP"; [ -d "$FIX_DIR" ] || FIX_DIR="$FIX_ROOT"

# ---- 3. build
build() {   # build <sha> <log> [<craft-libs rev>] -> sets BUILD_RC, BUILD_S, BUILD_ERR, LOCK_CHANGED
  local sha="$1" log="$2" rev="${3:-}" t0
  local -a cenv=()
  G checkout -q --force --detach "$sha" || { BUILD_RC=90; BUILD_ERR="checkout of $sha failed"; return; }
  G clean -ffdxq
  if [ -n "$rev" ]; then   # craft-libs mode: pin -> pin + PR, served from the local clone
    grep -rlF --include=Cargo.toml --include=Cargo.lock -- "$LIBS_PIN" "$REPO" | xargs -r -d '\n' sed -i "s/$LIBS_PIN/$rev/g"
    cenv=(CARGO_NET_GIT_FETCH_WITH_CLI=true GIT_CONFIG_COUNT=2 "GIT_CONFIG_KEY_0=url.file://$LREPO.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/storytold/craft-libs
      "GIT_CONFIG_KEY_1=url.file://$LREPO.insteadOf" GIT_CONFIG_VALUE_1=https://github.com/storytold/craft-libs.git)
  fi
  t0=$(date +%s)
  say "build $APP-cli at ${sha:0:7} (log $log)"
  ( cd "$REPO" && env ${cenv[@]+"${cenv[@]}"} CARGO_TARGET_DIR="$PRV_HOME/target/$APP" cargo build --release -p "$APP-cli" $JOBS ) > "$log" 2>&1
  BUILD_RC=$?
  BUILD_S=$(( $(date +%s) - t0 ))
  BUILD_ERR=""
  [ "$BUILD_RC" -ne 0 ] && BUILD_ERR="$(grep -E -A12 '^error(\[E[0-9]+\])?:' "$log" | head -60)"
  [ "$BUILD_RC" -ne 0 ] && [ -z "$BUILD_ERR" ] && BUILD_ERR="$(tail -30 "$log")"
  LOCK_CHANGED=""; [ "$LIBS" = 0 ] && [ -n "$(G status --porcelain -- Cargo.lock)" ] && LOCK_CHANGED=1
  say "build rc=$BUILD_RC in ${BUILD_S}s"
}
WORK="$PRV_HOME/work/$STEM"; rm -rf "$WORK"; mkdir -p "$WORK"
if [ -d "$PRV_HOME/target/$APP/release" ]; then TARGET_STATE="target/$APP reused"; else TARGET_STATE="target/$APP new"; fi
BUILD_LOG="$PRV_HOME/logs/$STEM.build.log"
if [ "$LIBS" = 0 ]; then build "$SHA" "$BUILD_LOG"
elif [ -n "$LIBS_ERR" ]; then BUILD_RC=91; BUILD_S=0; BUILD_ERR="$LIBS_ERR"; LOCK_CHANGED=""
else build "$APP_SHA" "$BUILD_LOG" "$LIBS_REV"; fi
CLI="$PRV_HOME/bin/$STEM"
[ "$LIBS" = 0 ] || export PRV_LABEL="craft-libs.$APP" PRV_LIBS=1 PRV_APP_SHA="$APP_SHA" PRV_LIBS_NOTE="$LIBS_NOTE" PRV_LIBS_AHEAD="$LIBS_AHEAD" PRV_LIBS_CONFLICT="$LIBS_ERR"
export PRV_APP="$APP" PRV_REPO="$REPO_FULL" PRV_PR="$PR" PRV_SHA="$SHA" PRV_HEAD_ARG="$HEAD_ARG" PRV_HEAD_MOVED="$HEAD_MOVED" PRV_BASE="$BASE" \
  PRV_MAIN="$MAIN" PRV_BEHIND="$BEHIND" PRV_ISSUES="$ISSUES" PRV_COMMITS="$COMMITS" PRV_BUILD_SECONDS="$BUILD_S" \
  PRV_BUILD_LOG="$BUILD_LOG" PRV_BUILD_ERROR="$BUILD_ERR" PRV_LOCK_CHANGED="$LOCK_CHANGED" PRV_FIX_SHA="$FIX_SHA" \
  PRV_FIX_DIR="$FIX_DIR" PRV_WORK="$WORK" PRV_HOST="$(uname -srm)" PRV_RUSTC="$(rustc --version 2>/dev/null)" \
  PRV_CARGO="$(cargo --version 2>/dev/null)" PRV_BUILD_CMD="cargo build --release -p $APP-cli" PRV_TARGET_STATE="$TARGET_STATE"
OUT_JSON="$RESULTS/$STEM.json"; OUT_MD="$RESULTS/$STEM-draft.md"
if [ "$BUILD_RC" -ne 0 ]; then
  export PRV_BUILD_STATUS=failed PRV_CLI="" PRV_BIN_SIZE=""
  python3 -I "$HERE/prv_draft.py" - "$OUT_JSON" "$OUT_MD"
  die 4 "build failed (see $BUILD_LOG)"
fi
cp -f "$PRV_HOME/target/$APP/release/$APP-cli" "$CLI"
export PRV_BUILD_STATUS=ok PRV_CLI="$CLI" PRV_BIN_SIZE="$(stat -c %s "$CLI")"

# ---- 4. checks on the branch
say "checks: $CHECK"
timeout 1800 python3 -I "$CHECK" "$CLI" "$FIX_DIR" "$WORK/checks.json" --work "$WORK/branch" | sed 's/^/  /'

# saved documents for the Office cross-check on the PC (Word/Excel), next to the results
OFFICE_DIR=""
case "$APP" in wordcraft|gridcraft)
  OFFICE_DIR="$RESULTS/$STEM-files"; rm -rf "$OFFICE_DIR"; mkdir -p "$OFFICE_DIR"
  find "$WORK/branch" -maxdepth 1 -type f \( -name '*.docx' -o -name '*.xlsx' -o -name '*.pdf' \) -exec cp -f {} "$OFFICE_DIR/" \;
  say "saved files for the Office cross-check: $OFFICE_DIR" ;;
esac
export PRV_OFFICE_DIR="$OFFICE_DIR"

# ---- 5. optional baseline (merge base with main), cached per base commit
BASE_JSON=""
if [ "$BASELINE" = 1 ] && [ -n "$BASE" ]; then
  BREF="$BASE"; [ "$LIBS" = 0 ] || BREF="$APP_SHA"
  BCLI="$PRV_HOME/bin/$APP-base-${BREF:0:7}"
  if [ ! -x "$BCLI" ]; then
    build "$BREF" "$PRV_HOME/logs/$APP-base-${BREF:0:7}.build.log"
    export PRV_BASE_BUILD_SECONDS="$BUILD_S"
    if [ "$BUILD_RC" -eq 0 ]; then cp -f "$PRV_HOME/target/$APP/release/$APP-cli" "$BCLI"
    else export PRV_BASE_BUILD_SECONDS="$BUILD_S (FAILED, rc $BUILD_RC)"; say "baseline build failed, no main column"; fi
  else
    export PRV_BASE_BUILD_SECONDS="cached"
  fi
  if [ -x "$BCLI" ]; then
    say "baseline checks (${BREF:0:7})"
    timeout 1800 python3 -I "$CHECK" "$BCLI" "$FIX_DIR" "$WORK/baseline.json" --work "$WORK/baseline" | sed 's/^/  /'
    BASE_JSON="$WORK/baseline.json"
  fi
elif [ "$BASELINE" = 1 ]; then
  say "no merge base with main found, baseline skipped"
fi

# ---- 6. result + draft
if [ ! -s "$WORK/checks.json" ]; then
  python3 -I "$HERE/prv_draft.py" - "$OUT_JSON" "$OUT_MD"
  die 5 "checks did not produce $WORK/checks.json"
fi
python3 -I "$HERE/prv_draft.py" "$WORK/checks.json" "$OUT_JSON" "$OUT_MD" $BASE_JSON
say "DONE $STEM"
