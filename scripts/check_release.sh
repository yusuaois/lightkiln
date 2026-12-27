#!/usr/bin/env bash
# Checks the version and the release notes before anything is built, and stops if something is wrong.
# main and hotfix/* are releases, so everything is checked. Other branches are trial builds, and only the format of the
# version is.
# Outputs tag, which names the packages, and draft, whether to create a draft release after the build.
set -euo pipefail

fail() {
  echo "::error::$1"
  exit 1
}

finish() { # tag, draft, text for the run's page
  printf 'tag=%s\ndraft=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
  printf '%s\n\nCommit: %s\n' "$3" "$(git log -1 --format='%h %s')" >> "$GITHUB_STEP_SUMMARY"
  exit 0
}

# ── Format of the version ──
line=$(sed -n 's/^version: *\([^[:space:]]*\).*/\1/p' pubspec.yaml)
# Each part has two digits in the Android version code.
[[ $line =~ ^([0-9]+\.[0-9]{1,2}\.[0-9]{1,2})(-[0-9A-Za-z.]+)?\+[0-9]+$ ]] ||
  fail "The version '$line' in pubspec.yaml is not valid. Write it like 3.0.1+99 or 3.1.0-beta.1+99, with at most two digits in the last two parts"
number=${BASH_REMATCH[1]}
tag=v$number${BASH_REMATCH[2]}

case $GITHUB_REF_NAME in
  main) ;;
  hotfix/*)
    # GitHub does not let a workflow create a release for a commit whose workflow files differ from main's.
    git fetch -q --depth 1 origin main
    git diff --quiet FETCH_HEAD HEAD -- .github/workflows ||
      fail "The workflow files differ from main. Run git checkout origin/main -- .github/workflows, commit, push and try again"
    ;;
  *) finish "v$number-test.${GITHUB_SHA::7}" false "Trial build of $tag, no draft. The packages are under Artifacts at the bottom of this page." ;;
esac

# ── Newer than every published version ──
tags=$(git ls-remote --tags --refs origin | sed 's|.*refs/tags/||')
grep -qxF "$tag" <<< "$tags" && fail "$tag is already published. Change the version in pubspec.yaml first"
last=$(grep -xE 'v[0-9]+\.[0-9]+\.[0-9]+' <<< "$tags" | sort -V | tail -1)
[ "$(printf '%s\n' "$last" "v$number" | sort -V | tail -1)" != "$last" ] ||
  fail "Version $number is not newer than the last release, $last"

# ── New release notes: the part before the first ---, which the app shows too ──
file=assets/changelog/CHANGELOG.md
grep -q '^---' $file || fail "$file has no --- line between the release notes and the download notes"
notes=$(sed '/^---/,$d' $file)
grep -qE '^[^#[:space:]]' <<< "$notes" || fail "$file has no release notes"
git fetch -q --depth 1 origin "refs/tags/$last:refs/tags/$last"
[ "$notes" != "$(git show "$last:$file" | sed '/^---/,$d')" ] || fail "$file still has the release notes of $last"

finish "$tag" true "Release $tag. When everything passes, a draft is created for you to publish."
