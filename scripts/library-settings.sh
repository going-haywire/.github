#!/usr/bin/env bash
# Give one library repository the organisation's settings: squash merges only and
# branches deleted on merge, the rulesets in rulesets/library/, the intake's labels.
#
#   scripts/library-settings.sh going-haywire/haybale-<name>           # show what it would do
#   scripts/library-settings.sh going-haywire/haybale-<name> --apply   # do it
#
# Another repository of the organisation, on purpose (a package with CI of its own, not
# library-ci.yml):
#
#   scripts/library-settings.sh going-haywire/<repo> --not-a-library [--check <name>]... [--apply]
#
# It gets the same merge settings and rulesets, but the PR gate requires the checks of the
# repository's own CI: those given with --check, or else every check that passed in the latest
# successful run of its .github/workflows/ci.yml on the default branch. The intake's labels
# are left out: such a repository has no pr-intake.yml to set them.
#
# Safe to run again: a ruleset of the same name is replaced, a label updated.
# Needs jq and gh, logged in as an admin of the repository. For a library the PR gate
# requires the checks of its ci.yml (`ci / lint`, `ci / tests (ubuntu-24.04)`).
set -euo pipefail

usage() {
  echo "usage: $0 going-haywire/haybale-<name> [--apply]" >&2
  echo "       $0 going-haywire/<repo> --not-a-library [--check <name>]... [--apply]" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
REPO=$1
shift
APPLY=false
LIBRARY=true
CHECKS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --apply) APPLY=true ;;
    --not-a-library) LIBRARY=false ;;
    --check)
      [[ $# -ge 2 && -n $2 ]] || usage
      CHECKS+=("$2")
      shift
      ;;
    *) usage ;;
  esac
  shift
done
if $LIBRARY; then
  [[ ${#CHECKS[@]} -eq 0 ]] || {
    echo "--check goes with --not-a-library: a library's checks are those of library-ci.yml" >&2
    exit 2
  }
  [[ $REPO == going-haywire/haybale-* ]] || {
    echo "$REPO is not a library of the organisation (going-haywire/haybale-*);" \
      "--not-a-library applies the settings to another repository of it on purpose" >&2
    exit 2
  }
else
  [[ $REPO == going-haywire/?* && $REPO != */*/* ]] || {
    echo "$REPO is not a repository of the organisation (going-haywire/<repo>)" >&2
    exit 2
  }
  [[ $REPO != going-haywire/haybale-* ]] || {
    echo "$REPO is a library: run it without --not-a-library" >&2
    exit 2
  }
fi
RULESETS=$(cd "$(dirname "$0")/.." && pwd)/rulesets/library

# step <description> <command...>: run the command with --apply, otherwise only name it.
step() {
  local what=$1
  shift
  if $APPLY; then
    "$@" >/dev/null
    echo "  done   $what"
  else
    echo "  would  $what"
  fi
}

[[ $(gh api "repos/$REPO" --jq .permissions.admin) == true ]] || {
  echo "this gh login is not an admin of $REPO" >&2
  exit 1
}
existing=$(gh api "repos/$REPO/rulesets" --jq '.[] | select(.source_type == "Repository") | [.name, .id] | @tsv')

# Not a library: the PR gate's required checks, as JSON [{context, integration_id}].
if ! $LIBRARY; then
  ACTIONS_APP=15368 # GitHub Actions, the app the library rulesets name too
  if [[ ${#CHECKS[@]} -gt 0 ]]; then
    required=$(printf '%s\n' "${CHECKS[@]}" |
      jq -R --argjson app "$ACTIONS_APP" '{context: ., integration_id: $app}' | jq -s .)
    checks_from="given with --check"
  else
    branch=$(gh api "repos/$REPO" --jq .default_branch)
    run=$(gh api "repos/$REPO/actions/workflows/ci.yml/runs?branch=$branch&status=success&per_page=1" \
      --jq '.workflow_runs[0] | select(. != null) | "\(.check_suite_id) \(.html_url)"') || run=
    [[ -n $run ]] || {
      echo "no successful run of .github/workflows/ci.yml on $REPO's $branch: name the checks with --check" >&2
      exit 1
    }
    read -r suite run_url <<<"$run"
    required=$(gh api --paginate "repos/$REPO/check-suites/$suite/check-runs" \
      --jq '.check_runs[] | select(.conclusion == "success") | {context: .name, integration_id: .app.id}' |
      jq -s 'unique_by(.context)')
    [[ $(jq length <<<"$required") -gt 0 ]] || {
      echo "the run $run_url has no check that passed: name the checks with --check" >&2
      exit 1
    }
    checks_from="from ci.yml's latest successful run on $branch, $run_url"
  fi
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
fi

echo "$REPO:"
$LIBRARY || echo "  not a library: the PR gate requires its own CI's checks ($checks_from):"
$LIBRARY || jq -r '.[] | "           \(.context)"' <<<"$required"
step "merge settings: squash only, delete branch on merge" \
  gh api -X PATCH "repos/$REPO" \
  -F allow_squash_merge=true -F allow_merge_commit=false -F allow_rebase_merge=false \
  -F delete_branch_on_merge=true

for file in "$RULESETS"/*.json; do
  name=$(jq -r .name "$file")
  from=$(basename "$file")
  if ! $LIBRARY && jq -e '.rules[] | select(.type == "required_status_checks")' "$file" >/dev/null; then
    jq --argjson checks "$required" \
      '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks) = $checks' \
      "$file" >"$TMP/$from"
    file=$TMP/$from
    from="$from, its required checks replaced"
  fi
  id=$(awk -F'\t' -v name="$name" '$1 == name { print $2 }' <<<"$existing")
  if [[ -n $id ]]; then
    step "ruleset \"$name\": replace ($id) with $from" \
      gh api -X PUT "repos/$REPO/rulesets/$id" --input "$file"
  else
    step "ruleset \"$name\": create from $from" \
      gh api -X POST "repos/$REPO/rulesets" --input "$file"
  fi
done

if $LIBRARY; then
  step 'label "needs introduction"' \
    gh label create "needs introduction" --repo "$REPO" --force --color FBCA04 \
    --description "PR from someone whose introduction is not accepted yet"
  step 'label "agent files"' \
    gh label create "agent files" --repo "$REPO" --force --color D93F0B \
    --description "Changes files that steer agents or CI; the maintainer reads every line"
else
  echo '  skip   labels "needs introduction", "agent files": the library intake sets them, and this repository has none'
fi

if $APPLY; then
  echo "Now:"
  gh api "repos/$REPO" --jq \
    '"  squash only: \(.allow_squash_merge and (.allow_merge_commit | not) and (.allow_rebase_merge | not)), delete branch on merge: \(.delete_branch_on_merge)"'
  gh api "repos/$REPO/rulesets" --jq \
    '.[] | select(.source_type == "Repository") | "  ruleset \(.id) \(.name) (\(.target), \(.enforcement))"'
else
  echo "Nothing changed. Run again with --apply to do it."
fi
