#!/bin/bash

# Exercise the complete host-side 'debcraft update' workflow with a real Debian
# package and upstream release. No container tool is required or used.

set -e
set -o pipefail

TEST_CMD_PATH="$(readlink --canonicalize-existing --verbose "$0")"
DEBCRAFT_TEST_SRC_DIR="$(dirname "$TEST_CMD_PATH")"
DEBCRAFT_SRC_DIR="$(dirname "$DEBCRAFT_TEST_SRC_DIR")"
DEBCRAFT_CMD="$DEBCRAFT_SRC_DIR/debcraft.sh"
TEST_TMPDIR="$(mktemp --directory)"
trap 'rm -rf "$TEST_TMPDIR"' EXIT

function fail() {
  echo "ERROR: $*" >&2
  exit 1
}

for command in curl dpkg dpkg-parsechangelog dpkg-query gbp git gpg jq pristine-tar uscan
 do
  if ! command -v "$command" > /dev/null 2>&1
  then
    fail "Required update test dependency '$command' is not installed"
  fi
done

export TERM="${TERM:-dumb}"
# Accept the Merge Request and final review prompts, and make the changelog
# editor non-interactive. Three newlines also tolerate additional confirmations.
export EDITOR=true
export VISUAL=true
export GIT_EDITOR=true
export DEBIAN_EDITOR=true
# dch requires a maintainer identity even though the temporary repository has
# git user.name and user.email configured. Avoid warnings and confirmation
# prompts on minimal CI images where neither DEBEMAIL nor EMAIL is set.
export DEBFULLNAME='Debcraft Test'
export DEBEMAIL='debcraft@example.com'
export GIT_MERGE_AUTOEDIT=no
export GIT_TERMINAL_PROMPT=0

echo "Using directory $TEST_TMPDIR for the update integration test"
cd "$TEST_TMPDIR"
gbp clone --pristine-tar --debian-branch=debian/latest \
  https://salsa.debian.org/debian/entr.git entr
cd entr

# Recreate the 5.8 state on every branch, even after the real packaging
# repository has advanced. Keep newer Debian tags so the archive check can
# recognize those uploads, but remove newer upstream tags for a fresh import.
git reset --hard debian/5.8-1
git branch --force upstream/latest upstream/5.8
PRISTINE_TAR_BASE="$(git log --format='%H' --max-count=1 \
  --grep='entr_5\.8\.orig\.tar' pristine-tar)"
if [ -z "$PRISTINE_TAR_BASE" ]
then
  fail "Unable to locate the pristine-tar commit for entr 5.8"
fi
git branch --force pristine-tar "$PRISTINE_TAR_BASE"
for tag in $(git tag --list 'upstream/*')
do
  if dpkg --compare-versions "${tag#upstream/}" gt 5.8
  then
    git tag --delete "$tag"
  fi
done

git config user.name 'Debcraft Test'
git config user.email 'debcraft@example.com'
git config commit.gpgsign false
git config tag.gpgSign false

# Never sign test tags. This overrides both the package configuration and any
# signing configuration inherited from the host.
sed --in-place 's/^sign-tags = True$/sign-tags = False/' debian/gbp.conf

# entr 5.8 already uses uscan v5 syntax, which devscripts older than 2.25.18
# cannot read. Keep the test runnable on Debian stable by using the equivalent
# v4 syntax only in the temporary checkout. Newer hosts test the original file.
if dpkg --compare-versions "$(dpkg-query -W -f='${Version}' devscripts)" lt 2.25.18 && \
   grep --quiet '^Version: 5' debian/watch
then
  cat > debian/watch <<'EOF'
version=4
opts=pgpsigurlmangle=s/$/.asc/ \
  https://eradman.com/entrproject/code/entr-(.*)\.tar\.gz
EOF
fi

# Use a local bare packaging remote so 'gbp pull' synchronizes with this
# fixture instead of fast-forwarding or rejecting a divergence from the live
# Salsa repository. The initial clone above still tests the real repository.
PACKAGING_REMOTE="$TEST_TMPDIR/entr-packaging.git"
sed --in-place "s|^Vcs-Git: .*|Vcs-Git: $PACKAGING_REMOTE|" debian/control

# Commit test-only configuration so gbp starts with a clean checkout. This does
# not change the base release under test: the changelog remains at 5.8-1.
git add debian/control debian/gbp.conf debian/watch
git commit --message 'Prepare non-interactive update test'
git clone --bare --quiet . "$PACKAGING_REMOTE"
git remote set-url origin "$PACKAGING_REMOTE"
git fetch origin --prune --tags

START_VERSION="$(dpkg-parsechangelog -S Version)"
if [ "$START_VERSION" != '5.8-1' ]
then
  fail "Expected to start at entr 5.8-1, got $START_VERSION"
fi

set +e
printf '\n\n\n' | timeout 300 "$DEBCRAFT_CMD" update > "$TEST_TMPDIR/update.log" 2>&1
UPDATE_STATUS=$?
set -e
cat "$TEST_TMPDIR/update.log"
if [ "$UPDATE_STATUS" -ne 0 ]
then
  fail "debcraft update exited with status $UPDATE_STATUS"
fi

RESULT_VERSION="$(dpkg-parsechangelog -S Version)"
UPSTREAM_VERSION="${RESULT_VERSION%-*}"
if ! dpkg --compare-versions "$UPSTREAM_VERSION" gt 5.8
then
  fail "Expected an upstream version newer than 5.8, got $RESULT_VERSION"
fi

git rev-parse --quiet --verify "refs/tags/upstream/$UPSTREAM_VERSION" > /dev/null || \
  fail "Missing upstream/$UPSTREAM_VERSION tag after update"

if [ -n "$(git status --porcelain)" ]
then
  git status --short >&2
  fail "Update left uncommitted changes"
fi
if [ -n "$(git branch --list 'patch-queue/*')" ]
then
  git branch --list 'patch-queue/*' >&2
  fail "Update left a patch-queue branch behind"
fi
if git remote | grep --quiet --line-regexp 'vcs-git'
then
  fail "Update left its temporary vcs-git remote behind"
fi

for expected in \
  "Git branch 'debian/latest' is up-to-date with uploads to Debian" \
  "Successfully imported version $UPSTREAM_VERSION" \
  'Pre-populate debian/changelog'
do
  if ! grep --quiet --fixed-strings "$expected" "$TEST_TMPDIR/update.log"
  then
    fail "Update log does not contain expected step: $expected"
  fi
done

echo "PASS: debcraft update upgraded entr from $START_VERSION to $RESULT_VERSION"
echo "PASS: upstream tag, clean checkout, patch-queue cleanup and remote cleanup verified"
