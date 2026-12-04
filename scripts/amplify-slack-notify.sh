#!/usr/bin/env bash
# Post an Amplify deploy notification to Slack, listing the commits this
# deployment added: the first-parent commits since the last successful Amplify
# build of the same app + branch.
#
# Runs from amplify.yml's postBuild step. It never fails the build: every
# problem degrades to a "recent commits" message or a skipped post.
#
# Environment (set by Amplify unless noted):
#   AWS_APP_ID, AWS_BRANCH, AWS_JOB_ID  Amplify build context
#   SLACK_BOT_TOKEN                    Slack bot token (app env var)
#   NOTIFY_PREV_SHA                    optional: skip the Amplify lookup and use this commit
#   NOTIFY_DRY_RUN=1                   optional: print the message instead of posting it
#
# The Amplify lookup needs the app's service role to allow amplify:ListJobs
# (IAM role amplify-deploy-notify). Without it the message falls back to the
# last few commits, labelled as such.
#
# Try it locally:
#   NOTIFY_DRY_RUN=1 AWS_BRANCH=dev NOTIFY_PREV_SHA=<older sha> bash scripts/amplify-slack-notify.sh

# --- Per-repo settings ---------------------------------------------------------
REPO="Bluetail-aero/cessna-skyhawk"
APP_LABEL="" # shown as (`label`) after the repo name; empty for none
# Group commits by the folders they touch: "path-prefix|Heading". Leave empty
# for one flat list. A commit touching none of them goes under OTHER_HEADING.
COMMIT_GROUPS=()
OTHER_HEADING="Other"
# -------------------------------------------------------------------------------

MAX_LINES=25 # commits listed before "+N more"
FALLBACK_COUNT=10 # commits listed when there's no previous build to compare to
BRANCH="${AWS_BRANCH:-unknown}"

HEAD_SHA=$(git rev-parse HEAD 2>/dev/null) || {
  echo "amplify-slack-notify: not in a git checkout, skipping"
  exit 0
}
HEAD_SHORT=${HEAD_SHA:0:9}

# --- Find the commit of the previous successful build ------------------------
PREV_SHA="${NOTIFY_PREV_SHA:-}"
PREV_SOURCE="override"
LOOKUP_FAILED=""
if [ -z "$PREV_SHA" ] && [ -n "${AWS_APP_ID:-}" ] && command -v aws >/dev/null 2>&1; then
  PREV_SOURCE="amplify"
  # Jobs come newest first. This build is still RUNNING, so it isn't a SUCCEED
  # job yet; the jobId check is belt and braces. --no-paginate keeps it to one
  # page: with CLI paging the query runs per page and prints several commits.
  PREV_SHA=$(aws amplify list-jobs --app-id "$AWS_APP_ID" --branch-name "$BRANCH" --max-results 50 --no-paginate \
    --query "jobSummaries[?status=='SUCCEED' && jobId!='${AWS_JOB_ID:-}'] | [0].commitId" \
    --output text 2>/tmp/amplify-slack-notify.err)
  if [ $? -ne 0 ]; then
    echo "amplify-slack-notify: amplify list-jobs failed: $(head -c 300 /tmp/amplify-slack-notify.err)"
    PREV_SHA=""
    LOOKUP_FAILED=1
  fi
  [ "$PREV_SHA" = "None" ] && PREV_SHA=""
fi

# Make sure the previous commit is here and is an ancestor of HEAD. If it isn't
# (shallow clone, force-push, rollback to an older commit), fall back.
FALLBACK_REASON=""
if [ -n "$LOOKUP_FAILED" ]; then
  FALLBACK_REASON="couldn't look up the previous Amplify build"
elif [ -z "$PREV_SHA" ]; then
  FALLBACK_REASON="no previous successful build found"
else
  if ! git cat-file -e "${PREV_SHA}^{commit}" 2>/dev/null; then
    git fetch --quiet origin "$BRANCH" 2>/dev/null || true
    git cat-file -e "${PREV_SHA}^{commit}" 2>/dev/null || git fetch --quiet --unshallow origin 2>/dev/null || true
  fi
  if ! git cat-file -e "${PREV_SHA}^{commit}" 2>/dev/null; then
    FALLBACK_REASON="previous build's commit ${PREV_SHA:0:7} isn't in this clone"
  elif ! git merge-base --is-ancestor "$PREV_SHA" HEAD 2>/dev/null; then
    FALLBACK_REASON="previous build's commit ${PREV_SHA:0:7} isn't an ancestor of this one"
  fi
fi
echo "amplify-slack-notify: head=${HEAD_SHA} prev=${PREV_SHA:-none} (${PREV_SOURCE}) ${FALLBACK_REASON}"

if [ -z "$FALLBACK_REASON" ]; then
  COMMITS=$(git rev-list --first-parent "${PREV_SHA}..HEAD")
else
  COMMITS=$(git rev-list --first-parent -n "$FALLBACK_COUNT" HEAD)
fi
TOTAL=$(printf '%s\n' "$COMMITS" | grep -c . || true)

# --- Describe each commit ----------------------------------------------------
# Slack mrkdwn: & < > must be escaped in text.
slack_escape() {
  local s="$1"
  # Backslash the & in replacements: bash 5.2 reads a bare & as "the match".
  s=${s//&/\&amp;}
  s=${s//</\&lt;}
  s=${s//>/\&gt;}
  printf '%s' "$s"
}

# A GitHub merge commit's subject is "Merge pull request #N from org/branch";
# the PR title is the first line of its body. Show "<title> (#N)" instead.
commit_title() {
  local subject body
  subject=$(git log --format='%s' -1 "$1")
  if [[ "$subject" =~ ^Merge\ pull\ request\ \#([0-9]+)\ from ]]; then
    body=$(git log --format='%b' -1 "$1" | sed -n '/./{p;q;}')
    [ -n "$body" ] && subject="${body} (#${BASH_REMATCH[1]})"
  fi
  printf '%s' "$subject"
}

# Files a commit changed relative to its first parent. A bare `git diff-tree`
# prints nothing for a merge commit, so diff against ^1.
changed_files() {
  if git rev-parse --verify --quiet "$1^1" >/dev/null; then
    git diff --name-only "$1^1" "$1"
  else
    git show --name-only --format= "$1"
  fi
}

NL=$'\n'
GROUP_LINES=()
OTHER_LINES=""
LISTED=0
for SHA in $COMMITS; do
  [ "$LISTED" -ge "$MAX_LINES" ] && break
  LISTED=$((LISTED + 1))
  ENTRY="• <https://github.com/${REPO}/commit/${SHA}|${SHA:0:7}> $(slack_escape "$(commit_title "$SHA")")"
  if [ ${#COMMIT_GROUPS[@]} -eq 0 ]; then
    OTHER_LINES+="${NL}${ENTRY}"
    continue
  fi
  FILES=$(changed_files "$SHA")
  MATCHED=false
  for i in "${!COMMIT_GROUPS[@]}"; do
    PREFIX=${COMMIT_GROUPS[$i]%%|*}
    if printf '%s\n' "$FILES" | grep -q "^${PREFIX}"; then
      GROUP_LINES[$i]="${GROUP_LINES[$i]:-}${NL}${ENTRY}"
      MATCHED=true
    fi
  done
  $MATCHED || OTHER_LINES+="${NL}${ENTRY}"
done

# --- Build the message --------------------------------------------------------
MESSAGE=":rocket: Amplify build succeeded for \`${REPO}\`"
[ -n "$APP_LABEL" ] && MESSAGE+=" (\`${APP_LABEL}\`)"
MESSAGE+=" on *${BRANCH}*"
MESSAGE+="${NL}Branch \`${BRANCH}\` → <https://github.com/${REPO}/commit/${HEAD_SHA}|${HEAD_SHORT}>"

if [ -n "$FALLBACK_REASON" ]; then
  MESSAGE+="${NL}${NL}_Recent commits (${FALLBACK_REASON}, so this may include commits already deployed):_"
elif [ "$TOTAL" -eq 0 ]; then
  MESSAGE+="${NL}${NL}_Redeploy of the same commit: no new commits._"
else
  PLURAL="commits"
  [ "$TOTAL" -eq 1 ] && PLURAL="commit"
  MESSAGE+="${NL}${NL}_${TOTAL} new ${PLURAL} since <https://github.com/${REPO}/commit/${PREV_SHA}|${PREV_SHA:0:7}>"
  MESSAGE+=" (<https://github.com/${REPO}/compare/${PREV_SHA}...${HEAD_SHA}|compare>):_"
fi

if [ ${#COMMIT_GROUPS[@]} -eq 0 ]; then
  [ -n "$OTHER_LINES" ] && MESSAGE+="${NL}${OTHER_LINES}"
else
  for i in "${!COMMIT_GROUPS[@]}"; do
    [ -n "${GROUP_LINES[$i]:-}" ] && MESSAGE+="${NL}${NL}*${COMMIT_GROUPS[$i]#*|}*${GROUP_LINES[$i]}"
  done
  [ -n "$OTHER_LINES" ] && MESSAGE+="${NL}${NL}*${OTHER_HEADING}*${OTHER_LINES}"
fi
if [ "$TOTAL" -gt "$LISTED" ] && [ -z "$FALLBACK_REASON" ]; then
  MESSAGE+="${NL}${NL}_+$((TOTAL - LISTED)) more: see compare link above._"
fi
MESSAGE+="${NL}${NL}:checkered_flag: :tada:"

# --- Post --------------------------------------------------------------------
case "$BRANCH" in
  dev) CHANNEL="feed-qa-deployments" ;;
  staging) CHANNEL="feed-staging-deployments" ;;
  master) CHANNEL="feed-prod-deployments" ;;
  *) CHANNEL="" ;;
esac

if [ "${NOTIFY_DRY_RUN:-}" = "1" ]; then
  echo "amplify-slack-notify: dry run, channel=${CHANNEL:-none}"
  printf '%s\n' "$MESSAGE"
  exit 0
fi

if [ -z "$CHANNEL" ] || [ -z "${SLACK_BOT_TOKEN:-}" ]; then
  echo "amplify-slack-notify: skipping Slack (branch=${BRANCH}, token set=$([ -n "${SLACK_BOT_TOKEN:-}" ] && echo yes || echo no))"
  exit 0
fi

python3 -c 'import json,sys; print(json.dumps({"channel": sys.argv[1], "text": sys.argv[2]}))' "$CHANNEL" "$MESSAGE" |
  curl -s -X POST https://slack.com/api/chat.postMessage \
    -H "Authorization: Bearer ${SLACK_BOT_TOKEN}" \
    -H "Content-Type: application/json; charset=utf-8" \
    --data-binary @- || echo "amplify-slack-notify: Slack post failed"
echo
exit 0
