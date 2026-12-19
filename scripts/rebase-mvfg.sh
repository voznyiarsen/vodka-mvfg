#!/usr/bin/env bash
# Rebase the MVFG port onto a new upstream Vodka release tag.
#
# Usage: scripts/rebase-mvfg.sh <upstream-tag> [--push] [--branch=<name>]
#   e.g. scripts/rebase-mvfg.sh v0.7.6 --push
#
# Creates branch port-mvfg-v<ver> (dots removed: v0.7.6 -> port-mvfg-v076)
# from the upstream tag, cherry-picks every commit in
# scripts/mvfg-port-commits.txt (in order), retargets the build workflow
# (trigger branch + package --version), and optionally pushes the branch.
# A push made with a personal credential triggers build-mvfg.yml by itself;
# a push made with GITHUB_TOKEN does not (GitHub anti-recursion), so the
# scheduled workflow (.github/workflows/rebase-mvfg.yml) dispatches the
# build explicitly afterwards.
#
# Conflicts: only CHANGELOG.md is auto-resolved (upstream's new release
# section is kept and the fork's Unreleased MVFG entry is moved back to
# the top — the one conflict a version bump reliably produces). Any other
# conflict aborts the cherry-pick and exits nonzero without pushing, so a
# human resolves it locally and re-runs.
#
# Maintenance: when a new fix lands on the current port branch, append its
# SHA to scripts/mvfg-port-commits.txt (in branch order).
set -euo pipefail

UPSTREAM_URL="https://github.com/skuza-oss/vodka.git"
TAG=""
PUSH=0
BRANCH_OVERRIDE=""
for a in "$@"; do
  case "$a" in
    --push) PUSH=1 ;;
    --branch=*) BRANCH_OVERRIDE="${a#--branch=}" ;;
    -h|--help)
      echo "usage: $0 <upstream-tag> [--push] [--branch=<name>]" >&2
      exit 2 ;;
    v*) TAG="$a" ;;
    *) echo "rebase-mvfg: unknown argument: $a" >&2; exit 2 ;;
  esac
done
[ -n "$TAG" ] || { echo "rebase-mvfg: upstream tag required (e.g. v0.7.6)" >&2; exit 2; }

VER="${TAG#v}"
BRANCH="${BRANCH_OVERRIDE:-port-mvfg-v${VER//.}}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIST_FILE="$SCRIPT_DIR/mvfg-port-commits.txt"

resolve_changelog() {
  # Keep upstream's section(s), then move the fork's Unreleased block back
  # to the top. Handles repeated conflict hunks if any.
  python3 - "$1" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
lines = p.read_text().splitlines(keepends=True)
while any(l.startswith('<<<<<<<') for l in lines):
    s = next(i for i, l in enumerate(lines) if l.startswith('<<<<<<<'))
    m = next(i for i, l in enumerate(lines) if i > s and l.startswith('======='))
    e = next(i for i, l in enumerate(lines) if i > m and l.startswith('>>>>>>>'))
    lines = lines[:s] + lines[s+1:m] + ['\n'] + lines[m+1:e] + lines[e+1:]
text = ''.join(lines)
if '## Unreleased' in text:
    raw = text.splitlines(keepends=True)
    s = next(i for i, l in enumerate(raw) if l.startswith('## Unreleased'))
    e = next((i for i, l in enumerate(raw) if i > s and l.startswith('## ')), len(raw))
    block = raw[s:e]
    rest = raw[:s] + raw[e:]
    # Insert after "# Changelog" and its blank line.
    at = 2 if len(rest) > 1 and rest[1].strip() == '' else 1
    text = ''.join(rest[:at] + block + ['\n'] + rest[at:])
p.write_text(text)
PY
}

git fetch "$UPSTREAM_URL" "refs/tags/$TAG:refs/tags/$TAG" >/dev/null 2>&1 \
  || git fetch "$UPSTREAM_URL" "refs/tags/$TAG:refs/tags/$TAG"
BASE="$(git rev-parse "$TAG^{commit}")"
echo "rebase-mvfg: upstream $TAG ($BASE) -> branch $BRANCH"

if git ls-remote --heads origin "$BRANCH" 2>/dev/null | grep -q .; then
  echo "rebase-mvfg: branch $BRANCH already exists on origin; nothing to do"
  exit 0
fi
if git rev-parse --verify "refs/heads/$BRANCH" >/dev/null 2>&1; then
  echo "rebase-mvfg: local branch $BRANCH already exists; delete it or pass --branch=<other>" >&2
  exit 1
fi

git checkout -b "$BRANCH" "$BASE"

if [ -f "$LIST_FILE" ]; then
  mapfile -t COMMITS < <(grep -vE '^\s*(#|$)' "$LIST_FILE")
else
  COMMITS=(9f05fc6 2767b57 4ed676f 81b2f98 13f6da3 524a64b d34a2bf 4f23437 23ff487 248c279 d751133 5299cfd 5734b86)
fi
echo "rebase-mvfg: cherry-picking ${#COMMITS[@]} port commits"
for sha in "${COMMITS[@]}"; do
  if git cherry-pick "$sha" >/dev/null 2>&1; then
    continue
  fi
  unmerged="$(git diff --name-only --diff-filter=U)"
  if [ "$unmerged" = "CHANGELOG.md" ]; then
    echo "rebase-mvfg: $sha conflicts only in CHANGELOG.md; auto-resolving"
    resolve_changelog CHANGELOG.md
    git add CHANGELOG.md
    GIT_EDITOR=true git cherry-pick --continue >/dev/null
    continue
  fi
  echo "rebase-mvfg: cherry-pick $sha conflicts in:" >&2
  echo "$unmerged" >&2
  echo "rebase-mvfg: resolve manually, then finish the cherry-pick series" >&2
  git cherry-pick --abort
  exit 1
done

# Retarget the build workflow at the new branch/version.
python3 - "$VER" "$BRANCH" <<'PY'
import pathlib, re, sys
ver, branch = sys.argv[1], sys.argv[2]
p = pathlib.Path('.github/workflows/build-mvfg.yml')
text = p.read_text()
text = re.sub(r'branches: \[.*\]', f'branches: [{branch}]', text, count=1)
text = re.sub(r'--version [0-9.]+', f'--version {ver}', text, count=1)
text = re.sub(r'VODKA_VERSION: "[0-9.]+"', f'VODKA_VERSION: "{ver}"', text, count=1)
p.write_text(text)
PY
git add .github/workflows/build-mvfg.yml
if ! git diff --cached --quiet; then
  git commit -m "ci: trigger $BRANCH, package version $VER" >/dev/null
fi

echo "rebase-mvfg: $BRANCH ready (diff vs $TAG:)"
git diff --stat "$TAG" HEAD | tail -3
if [ "$PUSH" -eq 1 ]; then
  git push origin "$BRANCH"
  echo "rebase-mvfg: pushed $BRANCH"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "created=$BRANCH" >> "$GITHUB_OUTPUT"
  fi
fi
