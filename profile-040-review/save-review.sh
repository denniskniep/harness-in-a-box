#!/usr/bin/env bash
# Post NEW findings from .pr/review.json back to the PR as comments. Duplication is detected by
# fetching the PR's current comment threads live and skipping any finding whose text already
# matches an existing (non-deleted, non-system) comment -- no local "posted" bookkeeping.
# Auth: AZURE_DEVOPS__PAT env var.
#
# Usage:
#   save-review.sh            -> posts new findings for the PR in .pr/azdo-pr.json
#   save-review.sh --selftest -> offline sanity check
set -euo pipefail

API_VERSION="7.1"

if [[ "${1:-}" == "--selftest" ]]; then
    test_url() {
        local url="$1" exp_org="$2" exp_project="$3" exp_repo="$4" exp_id="$5"
        if [[ "$url" =~ ^https://dev\.azure\.com/([^/]+)/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]] \
            || [[ "$url" =~ ^https://([^./]+)\.visualstudio\.com/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]]; then
            [[ "${BASH_REMATCH[1]}" == "$exp_org" && "${BASH_REMATCH[2]}" == "$exp_project" \
                && "${BASH_REMATCH[3]}" == "$exp_repo" && "${BASH_REMATCH[4]}" == "$exp_id" ]] \
                || { echo "FAIL: $url -> ${BASH_REMATCH[*]}" >&2; exit 1; }
        else
            echo "FAIL: did not match $url" >&2
            exit 1
        fi
    }
    test_url "https://dev.azure.com/myorg/myproject/_git/myrepo/pullrequest/42" myorg myproject myrepo 42
    test_url "https://myorg.visualstudio.com/myproject/_git/myrepo/pullrequest/7" myorg myproject myrepo 7

    fixture='{"findings":[
        {"file":"a.py","line":1,"type":"SUGGESTION","text":"pre-existing"},
        {"file":"b.py","line":2,"type":"SUGGESTION","text":"real bug"},
        {"file":"c.py","line":3,"type":"SUGGESTION","text":"already sent"}
    ]}'
    existing='["pre-existing","already sent"]'
    new="$(jq -c --argjson existing "$existing" \
        '[.findings | to_entries[] | . as $e | select(($existing | index($e.value.text)) == null) | $e.key]' <<<"$fixture")"
    [[ "$new" == "[1]" ]] || { echo "FAIL: expected new-finding index [1], got $new" >&2; exit 1; }

    echo "selftest ok"
    exit 0
fi

[[ -f .pr/azdo-pr.json ]] || { echo ".pr/azdo-pr.json not found -- run init-review first." >&2; exit 1; }
[[ -f .pr/review.json ]] || { echo ".pr/review.json not found -- run the pr-review skill first." >&2; exit 1; }
: "${AZURE_DEVOPS__PAT:?Missing PAT: set AZURE_DEVOPS__PAT env var.}"

PR_URL="$(jq -r '.pr.url' .pr/azdo-pr.json)"

# ponytail: org/project/repo segments aren't percent-decoded from the URL here; fine while
# these stay plain slugs -- add urllib-style decoding if a '%'-encoded org/project name shows up.
if [[ "$PR_URL" =~ ^https://dev\.azure\.com/([^/]+)/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]]; then
    ORG="${BASH_REMATCH[1]}"; PROJECT="${BASH_REMATCH[2]}"; REPO="${BASH_REMATCH[3]}"; PR_ID="${BASH_REMATCH[4]}"
elif [[ "$PR_URL" =~ ^https://([^./]+)\.visualstudio\.com/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]]; then
    ORG="${BASH_REMATCH[1]}"; PROJECT="${BASH_REMATCH[2]}"; REPO="${BASH_REMATCH[3]}"; PR_ID="${BASH_REMATCH[4]}"
else
    echo "not a recognized Azure DevOps PR URL: $PR_URL" >&2
    exit 1
fi

urlencode() { jq -rn --arg s "$1" '$s|@uri'; }
BASE="https://dev.azure.com/$(urlencode "$ORG")/$(urlencode "$PROJECT")/_apis/git/repositories/$(urlencode "$REPO")/pullRequests/$PR_ID"

# curl -f discards the response body on error, which is where Azure DevOps puts the actual
# reason (e.g. missing PAT scope) -- capture it and print it instead of just the HTTP code.
azdo_curl() {
    local response http_code body
    response="$(curl -s -w '\n%{http_code}' -K <(printf 'user = ":%s"\n' "$AZURE_DEVOPS__PAT") "$@")"
    http_code="${response##*$'\n'}"
    body="${response%$'\n'*}"
    if (( http_code < 200 || http_code >= 300 )); then
        echo "Azure DevOps request failed (HTTP $http_code): $*" >&2
        echo "$body" >&2
        return 1
    fi
    printf '%s' "$body"
}

TOTAL="$(jq '.findings | length' .pr/review.json)"
echo "PR #$PR_ID: $TOTAL finding(s) in .pr/review.json. Fetching current PR comments..."

THREADS="$(azdo_curl "$BASE/threads?api-version=$API_VERSION")"
EXISTING="$(jq -c '[.value[] | select(.isDeleted | not) | .comments[]
    | select((.isDeleted | not) and (.commentType != "system")) | .content]' <<<"$THREADS")"
echo "Found $(jq 'length' <<<"$EXISTING") existing comment(s) on the PR."

NEW_INDEXES="$(jq -c --argjson existing "$EXISTING" \
    '[.findings | to_entries[] | . as $e | select(($existing | index($e.value.text)) == null) | $e.key]' .pr/review.json)"
COUNT="$(jq 'length' <<<"$NEW_INDEXES")"
echo "$COUNT of $TOTAL finding(s) are new (not already posted)."

if [[ "$COUNT" -eq 0 ]]; then
    echo "No new findings to post."
    exit 0
fi

for IDX in $(jq -c '.[]' <<<"$NEW_INDEXES"); do
    FINDING="$(jq -c ".findings[$IDX]" .pr/review.json)"

    CONTENT="$(jq -r '.text' <<<"$FINDING")"

    FILE="$(jq -r '.file // empty' <<<"$FINDING")"
    [[ -n "$FILE" && "$FILE" != /* ]] && FILE="/$FILE"
    LINE="$(jq -r '.line // empty' <<<"$FINDING")"

    echo "Posting finding [$IDX] ${FILE:+$FILE:$LINE }-- ${CONTENT:0:80}..."

    if [[ -n "$FILE" && -n "$LINE" ]]; then
        BODY="$(jq -n --arg content "$CONTENT" --arg file "$FILE" --argjson line "$LINE" '
            {comments: [{parentCommentId: 0, content: $content, commentType: "text"}],
             status: "active",
             threadContext: {filePath: $file,
                              rightFileStart: {line: $line, offset: 1},
                              rightFileEnd: {line: $line, offset: 1}}}')"
    else
        BODY="$(jq -n --arg content "$CONTENT" '
            {comments: [{parentCommentId: 0, content: $content, commentType: "text"}], status: "active"}')"
    fi

    azdo_curl -H "Content-Type: application/json" -X POST -d "$BODY" \
        "$BASE/threads?api-version=$API_VERSION" >/dev/null
    echo "  -> posted."
done

echo "Posted $COUNT new comment(s) to PR #$PR_ID."
