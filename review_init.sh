#!/usr/bin/env bash
# Host-side PR review launcher (run from the checkout, like claude.sh -- NOT inside the sandbox).
# Unlike the in-sandbox init-review (dropped), this runs on the host so it can pull/push over the
# network directly instead of pausing for you to run git commands yourself.
# Invoked via `review.sh init ...`; see review.sh for orchestration.
#
# Usage:
#   review_init.sh <azure-devops-pr-url>
#   review_init.sh --selftest -> offline sanity check
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SECRETS_FILE="$SCRIPT_DIR/profile-040-review/.secrets.env"
API_VERSION="7.1"

# Section headers group the commands below them, so the transcript reads as steps, not a wall of text.
step() { echo -e "\n== $* ==" >&2; }

# Every git call goes through here so the user sees exactly what got executed, indented under its step.
run() {
    echo "  \$ $*" >&2
    "$@"
}

fail() {
    echo "$1" >&2
    if [[ -n "${2:-}" ]]; then
        echo "  Run: $2" >&2
        read -r -p "  Execute it? [y/N] " CONFIRM
        if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
            echo "  \$ $2" >&2
            eval "$2"
            echo "  Done -- re-run the script to continue." >&2
        fi
    fi
    exit 1
}

load_secrets() {
    [[ -f "$SECRETS_FILE" ]] || fail "secrets file not found: $SECRETS_FILE"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        export "$line"
    done < "$SECRETS_FILE"
}

# curl -f discards the response body on error, which is where Azure DevOps puts the actual
# reason (e.g. missing PAT scope) -- capture it and print it instead of just the HTTP code.
# Preview shows the plain URL, not the -K auth-file plumbing (that's an implementation detail, not
# something the user needs to see or could usefully re-run by hand).
azdo_curl() {
    local url="$1" response http_code body
    echo "  GET $url" >&2
    response="$(curl -s -w '\n%{http_code}' -K <(printf 'user = ":%s"\n' "$AZURE_DEVOPS__PAT") "$url")"
    http_code="${response##*$'\n'}"
    body="${response%$'\n'*}"
    if (( http_code < 200 || http_code >= 300 )); then
        echo "Azure DevOps request failed (HTTP $http_code): $url" >&2
        echo "$body" >&2
        return 1
    fi
    printf '%s' "$body"
}

cmd_init() {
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

        ref="refs/heads/feature/x"
        name="${ref#refs/heads/}"
        [[ "$name" == "feature/x" ]] || { echo "FAIL: expected feature/x, got $name" >&2; exit 1; }
        [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] || { echo "FAIL: branch charset regex rejected valid name $name" >&2; exit 1; }
        [[ "feature; rm -rf /" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] && { echo "FAIL: branch charset regex accepted shell metacharacters" >&2; exit 1; }
        [[ "--upload-pack=touch /tmp/pwned" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] && { echo "FAIL: branch charset regex accepted a leading-dash flag-smuggling name" >&2; exit 1; }

        echo "selftest ok"
        exit 0
    fi

    local PR_URL="${1:?Usage: review_init.sh <azure-devops-pr-url>}"
    local ORG PROJECT REPO PR_ID

    step "1/4  Resolve PR"

    if [[ "$PR_URL" =~ ^https://dev\.azure\.com/([^/]+)/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]]; then
        ORG="${BASH_REMATCH[1]}"; PROJECT="${BASH_REMATCH[2]}"; REPO="${BASH_REMATCH[3]}"; PR_ID="${BASH_REMATCH[4]}"
    elif [[ "$PR_URL" =~ ^https://([^./]+)\.visualstudio\.com/([^/]+)/_git/([^/]+)/pullrequest/([0-9]+) ]]; then
        ORG="${BASH_REMATCH[1]}"; PROJECT="${BASH_REMATCH[2]}"; REPO="${BASH_REMATCH[3]}"; PR_ID="${BASH_REMATCH[4]}"
    else
        fail "not a recognized Azure DevOps PR URL: $PR_URL"
    fi
    echo "  org=$ORG project=$PROJECT repo=$REPO pr=#$PR_ID" >&2

    load_secrets
    : "${AZURE_DEVOPS__PAT:?Missing AZURE_DEVOPS__PAT in $SECRETS_FILE}"

    git rev-parse --is-inside-work-tree &>/dev/null || fail "not inside a git repository (cwd: $PWD)"

    ORIGIN_URL="$(git remote get-url origin 2>/dev/null)" || fail "no 'origin' remote configured in $PWD"
    [[ "$ORIGIN_URL" == *"$REPO" || "$ORIGIN_URL" == *"$REPO.git" ]] || \
        fail "cwd's origin ($ORIGIN_URL) does not match PR repository '$REPO' -- wrong repository checked out"

    if ! git check-ignore -q .pr; then
        read -r -p "  .pr is not gitignored. Add it to .gitignore? [y/N] " CONFIRM
        [[ "$CONFIRM" =~ ^[Yy]$ ]] && printf '\n.pr\n' >> .gitignore
    fi

    # ponytail: org/project/repo segments aren't percent-decoded from the URL here; fine while
    # these stay plain slugs -- add urllib-style decoding if a '%'-encoded org/project name shows up.
    urlencode() { jq -rn --arg s "$1" '$s|@uri'; }
    local BASE="https://dev.azure.com/$(urlencode "$ORG")/$(urlencode "$PROJECT")/_apis/git/repositories/$(urlencode "$REPO")/pullRequests/$PR_ID"

    step "2/4  Fetch PR metadata and comments"

    mkdir -p .pr
    # Written to files rather than shell vars: big PRs blow the per-argument size limit
    # (E2BIG "Argument list too long") if the JSON is passed via --argjson.
    azdo_curl "$BASE?api-version=$API_VERSION" > .pr/detail.json
    azdo_curl "$BASE/threads?api-version=$API_VERSION" > .pr/threads.json
    echo "  $(jq '.value | length' .pr/threads.json) comment thread(s) fetched" >&2

    jq -n --argjson id "$PR_ID" --arg url "$PR_URL" --arg org "$ORG" --arg project "$PROJECT" \
        --arg repo "$REPO" --slurpfile detail .pr/detail.json --slurpfile threads .pr/threads.json '
        {
            pr: {
                id: $id,
                url: $url,
                organization: $org,
                project: $project,
                repository: $repo,
                title: $detail[0].title,
                status: $detail[0].status,
                sourceBranch: $detail[0].sourceRefName,
                targetBranch: $detail[0].targetRefName
            },
            comments: [
                $threads[0].value[]
                | select(.isDeleted | not)
                | {
                    threadId: .id,
                    status: .status,
                    file: (.threadContext.filePath // null),
                    line: (.threadContext.rightFileStart.line // .threadContext.leftFileStart.line // null),
                    comments: [
                        .comments[]
                        | select((.isDeleted | not) and (.commentType != "system"))
                        | {author: .author.displayName, content: .content, publishedDate: (.publishedDate // null)}
                    ]
                }
                | select(.comments | length > 0)
            ]
        }' > .pr/azdo-pr.json

    # Seeded findings use the same shape the pr-review skill's perspectives append later
    # (file/line/type/text), so .pr/review.json stays one uniform format and so this context is
    # visible to pr-review's perspectives. text is stored verbatim (not re-wrapped) so review_save.sh's
    # live dedup against the PR's actual comment content matches it exactly and never re-posts it.
    jq '{
        summary: .pr.title,
        findings: [
            .comments[]
            | {
                file: .file,
                line: .line,
                type: "SUGGESTION",
                text: .comments[0].content
            }
        ]
    }' .pr/azdo-pr.json > .pr/review.json
    echo "  .pr/azdo-pr.json, .pr/review.json written" >&2

    local TARGET_REF TARGET_BRANCH SOURCE_REF SOURCE_BRANCH CURRENT_BRANCH STATUS
    TARGET_REF="$(jq -r '.pr.targetBranch' .pr/azdo-pr.json)"
    TARGET_BRANCH="${TARGET_REF#refs/heads/}"
    [[ "$TARGET_BRANCH" =~ ^[a-zA-Z0-9._/-]+$ ]] || fail "PR target branch has unexpected characters: $TARGET_BRANCH"

    SOURCE_REF="$(jq -r '.pr.sourceBranch' .pr/azdo-pr.json)"
    SOURCE_BRANCH="${SOURCE_REF#refs/heads/}"
    [[ "$SOURCE_BRANCH" =~ ^[a-zA-Z0-9._/-]+$ ]] || fail "PR source branch has unexpected characters: $SOURCE_BRANCH"

    CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
    [[ "$CURRENT_BRANCH" == "$TARGET_BRANCH" ]] || \
        fail "expected to be on target branch '$TARGET_BRANCH', currently on '$CURRENT_BRANCH'" "git checkout $TARGET_BRANCH"

    step "3/4  Sync branches"

    STATUS="$(git status --porcelain)"
    if [[ -n "$STATUS" ]]; then
        echo "  Uncommitted changes present:" >&2
        echo "$STATUS" | sed 's/^/    /' >&2
        echo "  Run: git stash --include-untracked" >&2
        read -r -p "  Execute it? [y/N] " CONFIRM
        if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
            run git stash --include-untracked
        else
            echo "  Continuing with uncommitted changes anyway." >&2
        fi
    fi

    # We're on the host (not confined by the sandbox's network policy), so pull/push can run
    # directly instead of pausing for the user to do it outside the sandbox.
    run git fetch origin "+refs/heads/${SOURCE_BRANCH}:refs/heads/${SOURCE_BRANCH}"
    run git pull --ff-only origin "$TARGET_BRANCH"
    run git merge --no-commit --no-ff "$SOURCE_BRANCH"

    step "4/4  Ready"
    echo "  .pr/review.json written" >&2
    echo "  '$TARGET_BRANCH' up to date with origin" >&2
    echo "  '$SOURCE_BRANCH' merged into '$CURRENT_BRANCH' (uncommitted)" >&2
}

cmd_init "$@"
