#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/regen-patches.sh [--from-prettier <version>] [--keep]

Rebuild every patch in patches/ against the current app sources, so that each
one applies exactly (no offset, no fuzz). Author, date and message are kept.

  --from-prettier <version>  The patches were made on sources formatted by this
                             Prettier version. Use it after a Prettier upgrade.
  --keep                     Keep the work directory for inspection.
EOF
}

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SOURCE_DIR=${SOURCE_DIR:-$ROOT/source}
ASAR_FILE=$SOURCE_DIR/resources/app.asar
PATCH_DIR=$ROOT/patches
BIN=$ROOT/node_modules/.bin

FROM_PRETTIER=""
KEEP=0
while [ $# -gt 0 ]; do
  case $1 in
    --from-prettier) FROM_PRETTIER=${2:?missing version}; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

[ -f "$ASAR_FILE" ] || { echo "Missing $ASAR_FILE: run 'make source' first." >&2; exit 1; }
[ -x "$BIN/prettier" ] && [ -x "$BIN/asar" ] || { echo "Missing node tools: run 'make install_build_deps' first." >&2; exit 1; }

mapfile -t PATCHES < <(find "$PATCH_DIR" -maxdepth 1 -name '*.patch' | sort)
[ ${#PATCHES[@]} -gt 0 ] || { echo "No patch in $PATCH_DIR." >&2; exit 1; }
COUNT=${#PATCHES[@]}

WORK=$(mktemp -d)
if [ "$KEEP" = 1 ]; then echo "Work directory: $WORK"; else trap 'rm -rf "$WORK"' EXIT; fi
REPO=$WORK/repo

git_() {
  git -C "$REPO" -c core.hooksPath=/dev/null -c commit.gpgsign=false \
    -c core.autocrlf=false -c core.safecrlf=false -c advice.detachedHead=false "$@"
}

format() {
  local prettier=$1
  (cd "$REPO" && $prettier --write "build/*.{js,html}" --config "$ROOT/.prettierrc.json" \
    --ignore-path /dev/null --log-level warn)
}

reset_tree() {
  git_ rm -rqf --ignore-unmatch . >/dev/null
  git_ clean -fdxq
}

commit_base() {
  local prettier=$1 branch=$2
  git_ checkout -q --orphan "$branch"
  reset_tree
  "$BIN/asar" extract "$ASAR_FILE" "$REPO"
  format "$prettier"
  commit_tree_as_base
}

commit_tree_as_base() {
  git_ add -A
  GIT_AUTHOR_NAME=base GIT_AUTHOR_EMAIL=base@localhost GIT_AUTHOR_DATE="@0 +0000" \
    GIT_COMMITTER_NAME=base GIT_COMMITTER_EMAIL=base@localhost GIT_COMMITTER_DATE="@0 +0000" \
    git_ commit -qm base
}

commit_as() {
  local mbox=$1 info=$WORK/info msg=$WORK/msg
  git mailinfo -u "$msg" /dev/null < "$mbox" > "$info"
  local name email date subject
  name=$(sed -n 's/^Author: //p' "$info")
  email=$(sed -n 's/^Email: //p' "$info")
  date=$(sed -n 's/^Date: //p' "$info")
  [ -n "$date" ] || date=$(git -C "$ROOT" log -1 --format=%aD -- "$mbox" 2>/dev/null || true)
  [ -n "$date" ] || date=$(date -R)
  subject=$(sed -n 's/^Subject: //p' "$info")
  { printf '%s\n' "$subject"; [ -s "$msg" ] && { printf '\n'; cat "$msg"; }; } > "$WORK/commit-msg"
  git_ add -A
  GIT_AUTHOR_NAME=$name GIT_AUTHOR_EMAIL=$email GIT_AUTHOR_DATE=$date \
    GIT_COMMITTER_NAME=$name GIT_COMMITTER_EMAIL=$email GIT_COMMITTER_DATE=$date \
    git_ commit -q --allow-empty --cleanup=verbatim -F "$WORK/commit-msg"
}

apply_and_commit() {
  local mbox=$1 label=$2 out
  if ! out=$(patch -p1 -d "$REPO" --no-backup-if-mismatch -f < "$mbox" 2>&1); then
    echo "$out" >&2
    echo "Cannot apply $label: fix it by hand, then run this script again." >&2
    exit 1
  fi
  grep -qE 'offset|fuzz' <<<"$out" && echo "  $label: $(grep -cE 'offset|fuzz' <<<"$out") hunk(s) shifted"
  commit_as "$mbox"
}

export_commit() {
  git_ format-patch -q --no-signature --stdout -1 "$1"
}

mkdir -p "$REPO"
git -C "$REPO" init -q

PRETTIER="$BIN/prettier"

if [ -n "$FROM_PRETTIER" ]; then
  OLD_PRETTIER="npx -y prettier@$FROM_PRETTIER"
  echo "Apply patches on sources formatted by Prettier $FROM_PRETTIER"
  commit_base "$OLD_PRETTIER" old
  for p in "${PATCHES[@]}"; do apply_and_commit "$p" "$(basename "$p")"; done

  echo "Reformat each step with Prettier $("$BIN/prettier" --version)"
  git_ checkout -q --orphan normalized
  reset_tree
  git_ checkout "old~$COUNT" -- .
  format "$PRETTIER"
  commit_tree_as_base
  for c in $(git_ rev-list --reverse "old~$COUNT..old"); do
    reset_tree
    git_ checkout "$c" -- .
    format "$PRETTIER"
    export_commit "$c" > "$WORK/source.patch"
    commit_as "$WORK/source.patch"
  done
  SOURCE_BRANCH=normalized
else
  SOURCE_BRANCH=""
fi

echo "Apply patches on the current sources"
commit_base "$PRETTIER" final
if [ -n "$SOURCE_BRANCH" ]; then
  i=0
  for c in $(git_ rev-list --reverse "$SOURCE_BRANCH~$COUNT..$SOURCE_BRANCH"); do
    export_commit "$c" > "$WORK/step.patch"
    apply_and_commit "$WORK/step.patch" "$(basename "${PATCHES[$i]}")"
    i=$((i + 1))
  done
else
  for p in "${PATCHES[@]}"; do apply_and_commit "$p" "$(basename "$p")"; done
fi

echo "Export patches"
changed=0
i=0
for c in $(git_ rev-list --reverse "final~$COUNT..final"); do
  target=${PATCHES[$i]}
  export_commit "$c" > "$WORK/out.patch"
  if ! cmp -s "$WORK/out.patch" "$target"; then
    cp "$WORK/out.patch" "$target"
    echo "  updated $(basename "$target")"
    changed=$((changed + 1))
  fi
  i=$((i + 1))
done

echo "Check that every patch applies exactly"
git_ checkout -q -f "final~$COUNT"
for p in "${PATCHES[@]}"; do
  out=$(patch -p1 -d "$REPO" --no-backup-if-mismatch -f < "$p" 2>&1) || { echo "$out" >&2; exit 1; }
  if grep -qE 'offset|fuzz' <<<"$out"; then echo "$(basename "$p") still shifts" >&2; exit 1; fi
done
git_ add -A
git_ diff --cached --quiet final || { echo "Result differs from the expected sources." >&2; exit 1; }

echo "Done: $changed of $COUNT patch(es) updated."
