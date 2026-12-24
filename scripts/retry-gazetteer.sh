#!/usr/bin/env bash
#
# Start publish-gazetteer again for what a run left unbuilt.
#
# Called by the `retry` job of .github/workflows/publish-gazetteer.yml, after
# publish, whatever happened before it.
#
# Why it looks like this
# ----------------------
#   * A fresh run, not a loop in the build. Geofabrik is not down when a region
#     fails: one runner in five cannot reach download.geofabrik.de at all
#     ("Network is unreachable"), and it stays that way for the whole job, so
#     gazetteer-build.sh's own curl retries cannot help. A new run gets new
#     runners. The plan job talks to Geofabrik too and fails the same way, so
#     a failed plan is started again with the inputs it had.
#   * The regions come from pending.json on main, which promote-snapshot.sh has
#     just written: the snapshot's whole gap, not this run's guess at it.
#   * Bounded. ATTEMPT counts the runs before this one; after MAX_RETRIES the
#     script fails and the run with it, which is the one mail that means
#     somebody has to look. The runs before it end green when missing regions
#     are all that is wrong (SOFT_MISSING in the two publish scripts).
#   * The pauses grow (RETRY_DELAYS, seconds before retry 1, 2, 3...), for the
#     month Geofabrik really is away for an hour.
#   * Rehearsals are left alone: a rehearsal builds its regions from scratch,
#     so a run for the missing ones would drop the others.
set -euo pipefail

ATTEMPT="${ATTEMPT:-0}"
MAX_RETRIES="${MAX_RETRIES:-3}"
RETRY_DELAYS="${RETRY_DELAYS:-120 1200 3600}"
PLAN_RESULT="${PLAN_RESULT:?PLAN_RESULT must be the result of the plan job}"
GH_REPO="${GH_REPO:?GH_REPO must be set}"
REF="${REF:?REF must be the branch to run on}"
WORKFLOW="${WORKFLOW:-publish-gazetteer.yml}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

log() { printf '%s [gaz-retry] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
say() { log "$*"; printf '%s\n' "$*" >> "$SUMMARY"; }

case "$ATTEMPT$MAX_RETRIES" in *[!0-9]*) echo "::error::ATTEMPT and MAX_RETRIES must be numbers"; exit 1 ;; esac

if [ "${REHEARSAL:-0}" = 1 ]; then
  log "a rehearsal is not retried"
  exit 0
fi

scope="" regions="" tag="" why=""
case "$PLAN_RESULT" in
  failure)
    # Nothing was built or recorded: the same run again. workflow_run has no
    # inputs; it is a world run into the pending snapshot.
    scope="${INPUT_SCOPE:-world}" regions="${INPUT_REGIONS:-}" tag="${INPUT_TAG:-}"
    why="the plan job failed"
    ;;
  success)
    tag="${TAG:?TAG must be the snapshot the run published into}"
    pointer="$(gh api -H 'Accept: application/vnd.github.raw' \
      "repos/$GH_REPO/contents/pending.json?ref=main" 2>/dev/null || true)"
    regions="$(printf '%s' "$pointer" | python3 -c '
import json, sys
try:
    pointer = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
if pointer.get("tag") == sys.argv[1]:
    print(" ".join((pointer.get("gazetteer") or {}).get("missingRegions", [])))
' "$tag")"
    if [ -n "$regions" ]; then
      scope=custom
      why="$(printf '%s' "$regions" | wc -w | tr -d ' ') region(s) of \`$tag\` have no gazetteer yet"
    elif [ "${PUBLISH_FINISHED:-1}" != 1 ]; then
      # Publishing died before it could say what is missing (no group at all
      # delivered, or the upload broke): the same run again.
      scope="${INPUT_SCOPE:-world}" regions="${INPUT_REGIONS:-}"
      why="publishing into \`$tag\` did not finish"
    else
      log "no region of $tag is missing; nothing to retry"
      exit 0
    fi
    ;;
  *)
    log "plan was $PLAN_RESULT; nothing to retry"
    exit 0
    ;;
esac

if [ "$ATTEMPT" -ge "$MAX_RETRIES" ]; then
  echo "::error title=Gazetteer retries used up::$why after $MAX_RETRIES retries. Dispatch publish-gazetteer by hand${regions:+ with scope custom and: $regions}"
  say "**Gave up after $MAX_RETRIES retries:** $why."
  exit 1
fi

next=$(( ATTEMPT + 1 ))
delay=0 i=0
for d in $RETRY_DELAYS; do
  i=$(( i + 1 )); delay="$d"
  [ "$i" -lt "$next" ] || break
done
log "$why; retry $next of $MAX_RETRIES in ${delay}s"
sleep "$delay"

gh workflow run "$WORKFLOW" --repo "$GH_REPO" --ref "$REF" \
  -f scope="$scope" -f regions="$regions" -f tag="$tag" -f attempt="$next"
say "Started retry $next of $MAX_RETRIES ($why): scope \`$scope\`${regions:+, regions \`$regions\`}."
