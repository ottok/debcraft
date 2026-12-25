#!/bin/bash

# Fast regression tests for helpers and command-line parsing. These tests are
# offline and do not require Podman or Docker.

set -e
set -o pipefail

TEST_CMD_PATH="$(readlink --canonicalize-existing --verbose "$0")"
DEBCRAFT_TEST_SRC_DIR="$(dirname "$TEST_CMD_PATH")"
DEBCRAFT_SRC_DIR="$(dirname "$DEBCRAFT_TEST_SRC_DIR")"
DEBCRAFT_CMD="$DEBCRAFT_SRC_DIR/debcraft.sh"
TEST_NUMBER=0
TEST_TMPDIR="$(mktemp --directory)"
trap 'rm -rf "$TEST_TMPDIR"' EXIT

# These tests must never wait for interactive input. No editor is expected, so
# make an accidental invocation fail immediately instead of blocking the run.
export EDITOR=false
export VISUAL=false
export GIT_EDITOR=false
export GIT_MERGE_AUTOEDIT=no
export GIT_TERMINAL_PROMPT=0

function fail() {
  echo "ERROR: $*" >&2
  exit 1
}

function pass() {
  ((TEST_NUMBER=TEST_NUMBER+1))
  echo "PASS $TEST_NUMBER: $*"
}

function assert_equal() {
  if [ "$1" != "$2" ]
  then
    fail "$3: expected '$2', got '$1'"
  fi
}

function assert_contains() {
  if ! grep --quiet --fixed-strings "$2" "$1"
  then
    cat "$1" >&2
    fail "Output does not contain: $2"
  fi
}

function assert_not_contains() {
  if grep --quiet --fixed-strings "$2" "$1"
  then
    cat "$1" >&2
    fail "Output unexpectedly contains: $2"
  fi
}

function expect_option_error() {
  local expected="$1"
  shift
  local output="$TEST_TMPDIR/option-error-$TEST_NUMBER.log"
  if "$@" > "$output" 2>&1
  then
    cat "$output" >&2
    fail "Command unexpectedly succeeded: $*"
  fi
  assert_contains "$output" "$expected"
}

# Run the source-only releaser with external commands and absolute includes
# mocked. This exercises the real argument handling without requiring a
# container or a complete package build.
# shellcheck disable=SC2317,SC2329 # Mock functions are invoked by the sourced releaser
function run_source_only_releaser() {
  local test_dir="$1"
  local gbp_args_log="$2"
  (
    cd "$test_dir/source"
    DEBUG=""
    export DEBIAN_VERSION="1.0-1"
    export DEBCRAFT_FULL_BUILD=""
    export DEB_BUILD_OPTIONS=""
    GBP_ARGS_LOG="$gbp_args_log"

    function dpkg-parsechangelog() {
      case "${1:-}" in
        --show-field=source) echo 'test-package' ;;
        --show-field=version) echo '1.0-1' ;;
        *) return 1 ;;
      esac
    }

    function git() {
      case "${1:-}" in
        branch) return 0 ;;
        show-ref) return 1 ;;
        *) return 1 ;;
      esac
    }

    function gbp() {
      printf '%s\n' "$*" > "$GBP_ARGS_LOG"
    }

    function source() {
      case "$1" in
        /output.inc.sh)
          builtin source "$DEBCRAFT_SRC_DIR/src/container/output.inc.sh"
          ;;
        /pristine-tar.inc.sh)
          builtin source "$DEBCRAFT_SRC_DIR/src/container/pristine-tar.inc.sh"
          ;;
        /debcraft-analyzer.sh)
          :
          ;;
        *)
          return 1
          ;;
      esac
    }

    builtin source "$DEBCRAFT_SRC_DIR/src/container/debcraft-releaser.sh"
  )
}

cd "$DEBCRAFT_SRC_DIR"
DEBUG=""
# shellcheck source=src/container/output.inc.sh
source src/container/output.inc.sh
# shellcheck source=src/update-functions.inc.sh
source src/update-functions.inc.sh

assert_equal "$(debian_version_to_tag '1:2.0~rc1-1')" \
  'debian/1%2.0_rc1-1' "Debian version to tag conversion"
pass "Debian version conversion uses gbp's tag format and sanitation"

assert_equal "$(debian_version_series '1.2-3')" '' "Regular upload series"
assert_equal "$(debian_version_series '1.2-3~bpo12+1')" 'bpo12' "Backport series"
assert_equal "$(debian_version_series '1.2-3+deb12u1')" 'deb12u' "Stable update series"
assert_equal "$(debian_version_series '1.2-3~deb12u1')" 'deb12u' "Stable update series with tilde"
assert_equal "$(debian_version_series '1.2-3~exp1')" 'exp' "Experimental series"
pass "Debian version series detection"

for option in --distribution --container-command --host-architecture \
              --extra-repository --release-to --config
do
  expect_option_error "Parameter $option requires a value" \
    "$DEBCRAFT_CMD" build "$option"
done
expect_option_error "Parameter --distribution requires a value" \
  "$DEBCRAFT_CMD" build --distribution --copy
pass "Options reject missing values and following options as values"

expect_option_error "Parameter --yes is only used with actions 'release' and 'prune'" \
  "$DEBCRAFT_CMD" build --yes
pass "Explicit --yes is rejected for actions that do not use it"

YES_OUTPUT="$TEST_TMPDIR/inherited-yes.log"
if env YES_OPTION_GIVEN=true "$DEBCRAFT_CMD" update --distribution bookworm \
  > "$YES_OUTPUT" 2>&1
then
  fail "Invalid update --distribution combination unexpectedly succeeded"
fi
assert_contains "$YES_OUTPUT" "Parameter --distribution is not supported for action 'update'"
assert_not_contains "$YES_OUTPUT" "Parameter --yes is only used"
pass "Inherited YES_OPTION_GIVEN is not mistaken for an explicit --yes"

RELEASER_TEST_ROOT="$TEST_TMPDIR/releaser"
mkdir --parents "$RELEASER_TEST_ROOT/existing/source" "$RELEASER_TEST_ROOT/missing/source"
touch "$RELEASER_TEST_ROOT/existing/test-package_1.0.orig.tar.gz"

EXISTING_GBP_ARGS="$TEST_TMPDIR/releaser-existing-gbp-args.log"
if ! run_source_only_releaser "$RELEASER_TEST_ROOT/existing" "$EXISTING_GBP_ARGS" \
  > "$TEST_TMPDIR/releaser-existing.log" 2>&1
then
  cat "$TEST_TMPDIR/releaser-existing.log" >&2
  fail "Source-only releaser test with an existing orig tarball failed"
fi
assert_contains "$EXISTING_GBP_ARGS" " --git-no-create-orig -S"

MISSING_GBP_ARGS="$TEST_TMPDIR/releaser-missing-gbp-args.log"
if ! run_source_only_releaser "$RELEASER_TEST_ROOT/missing" "$MISSING_GBP_ARGS" \
  > "$TEST_TMPDIR/releaser-missing.log" 2>&1
then
  cat "$TEST_TMPDIR/releaser-missing.log" >&2
  fail "Source-only releaser test without an existing orig tarball failed"
fi
assert_not_contains "$MISSING_GBP_ARGS" " --git-no-create-orig"
assert_contains "$MISSING_GBP_ARGS" " -S"
pass "Source-only releases reuse existing orig tarballs and retain -S"

(
  # Emulate a host with no container commands at all. mkdir is a shell function
  # because the restricted PATH intentionally hides all external commands.
  # shellcheck disable=SC2123 # Restricting PATH is intentional in this test
  PATH=/nonexistent
  mkdir() { :; }
  log_debug() { :; }
  ACTION=update
  BUILD_DIRS_PATH="$TEST_TMPDIR/container-free-builds"
  CONTAINER_CMD=""
  # shellcheck source=src/config-general.inc.sh
  source "$DEBCRAFT_SRC_DIR/src/config-general.inc.sh"
  assert_equal "$DEBCRAFT_USES_CONTAINER" false "Update container usage"
  assert_equal "$CONTAINER_CMD" '' "Update container command"
  assert_equal "$CONTAINER_SUPPORTS_OVERLAYS" false "Update overlay support"
)
pass "Update configuration does not require a container tool"

# Run 'debcraft build' with a stub as the container tool that only records how
# it was called. This tests the host side of a regular bind-mount build the way
# non-interactive callers such as CI systems run it: without a terminal and on
# a detached HEAD, which is what checking out a tag or a commit results in. The
# container tests can't cover these, as they always build from a branch, and on
# GitLab CI always use Docker-in-Docker, which takes a different code path.
STUB_BUILD_ROOT="$TEST_TMPDIR/stub-build"
STUB_CONTAINER_LOG="$STUB_BUILD_ROOT/container.log"
STUB_RUN_LOG="$STUB_BUILD_ROOT/container-run.log"
STUB_OUTPUT="$STUB_BUILD_ROOT/debcraft.log"
mkdir --parents "$STUB_BUILD_ROOT/builds" "$STUB_BUILD_ROOT/home" \
  "$STUB_BUILD_ROOT/package/debian"

cat > "$STUB_BUILD_ROOT/podman" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_CONTAINER_LOG"
if [ "$1" == "--version" ]
then
  echo "podman version 5.4.2"
fi
EOF
chmod +x "$STUB_BUILD_ROOT/podman"

cat > "$STUB_BUILD_ROOT/package/debian/changelog" << 'EOF'
test-package (1.0-1) unstable; urgency=medium

  * Initial release.

 -- Debcraft Test <debcraft@example.com>  Thu, 24 Dec 2026 00:00:00 +0000
EOF
cat > "$STUB_BUILD_ROOT/package/debian/control" << 'EOF'
Source: test-package
Maintainer: Debcraft Test <debcraft@example.com>
Build-Depends: debhelper-compat (= 13)

Package: test-package
Architecture: all
Description: Debcraft test package
 Minimal package for testing how Debcraft runs containers.
EOF

git init --quiet "$STUB_BUILD_ROOT/package"
git -C "$STUB_BUILD_ROOT/package" config user.name 'Debcraft Test'
git -C "$STUB_BUILD_ROOT/package" config user.email 'debcraft@example.com'
git -C "$STUB_BUILD_ROOT/package" config commit.gpgsign false
git -C "$STUB_BUILD_ROOT/package" checkout --quiet -b debian/latest
git -C "$STUB_BUILD_ROOT/package" add debian
git -C "$STUB_BUILD_ROOT/package" commit --quiet -m 'Initial packaging'
STUB_COMMIT_ID="$(git -C "$STUB_BUILD_ROOT/package" rev-parse --short HEAD)"

# Run the given command in the test package with the stub as the container
# tool, and extract how the stub was asked to run the build container. Unset CI
# so that the terminal detection itself is tested and not just the CI check,
# and DOCKER_HOST so that the regular bind-mount code path is used.
function run_stub_build() {
  local description="$1"
  shift
  true > "$STUB_CONTAINER_LOG"
  if ! (
    cd "$STUB_BUILD_ROOT/package"
    env --unset=CI --unset=DOCKER_HOST \
      HOME="$STUB_BUILD_ROOT/home" \
      BUILD_DIRS_PATH="$STUB_BUILD_ROOT/builds" \
      CONTAINER_CMD="$STUB_BUILD_ROOT/podman" \
      STUB_CONTAINER_LOG="$STUB_CONTAINER_LOG" \
      "$@"
  ) < /dev/null > "$STUB_OUTPUT" 2>&1
  then
    cat "$STUB_OUTPUT" >&2
    fail "$description failed"
  fi
  grep '^run ' "$STUB_CONTAINER_LOG" > "$STUB_RUN_LOG" || true
  assert_contains "$STUB_RUN_LOG" "/debcraft-builder.sh"
}

run_stub_build "Build without a terminal" "$DEBCRAFT_CMD" build --skip-sources
assert_contains "$STUB_OUTPUT" "for build ID"
assert_contains "$STUB_OUTPUT" ".$STUB_COMMIT_ID+debian.latest'"
assert_not_contains "$STUB_RUN_LOG" " --tty "
pass "Build without a terminal does not request one for the container"

# The command 'script' runs the build in a pseudo-terminal
run_stub_build "Build in a terminal" script --quiet --return \
  --command "$(printf '%q ' "$DEBCRAFT_CMD" build --skip-sources)" /dev/null
assert_contains "$STUB_RUN_LOG" " --tty "
pass "Build in a terminal requests one for the container"

git -C "$STUB_BUILD_ROOT/package" checkout --quiet --detach
run_stub_build "Build on a detached HEAD" "$DEBCRAFT_CMD" build --skip-sources
assert_contains "$STUB_OUTPUT" ".$STUB_COMMIT_ID+$STUB_COMMIT_ID'"
pass "Build on a detached HEAD falls back to the commit id as branch name"

REVERT_REPO="$TEST_TMPDIR/revert"
git init --quiet "$REVERT_REPO"
cd "$REVERT_REPO"
git config user.name 'Debcraft Test'
git config user.email 'debcraft@example.com'
git config commit.gpgsign false
# A global tag.gpgSign=true would otherwise make plain 'git tag' annotated and
# open an editor for its message.
git config tag.gpgSign false

git checkout --quiet -b upstream/latest
echo 'upstream 5.8' > upstream.txt
git add upstream.txt
git commit --quiet -m 'Upstream 5.8'
UPSTREAM_BRANCH=upstream/latest
UPSTREAM_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse HEAD)"

git checkout --quiet -b debian/latest
mkdir debian
echo 'debian 5.8' > debian/state
git add debian/state
git commit --quiet -m 'Debian 5.8'
DEBIAN_BRANCH=debian/latest
DEBIAN_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse HEAD)"
PRISTINE_TAR=False

git checkout --quiet upstream/latest
echo 'upstream 5.9' > upstream.txt
git commit --quiet -am 'Upstream 5.9'
git tag upstream/5.9
git tag upstream/test-extra
unset TAGS_TO_DELETE
revert_import

assert_equal "$(git rev-parse upstream/latest)" "$UPSTREAM_BRANCH_COMMIT_ID_BEFORE" \
  "Upstream branch rollback"
assert_equal "$(git rev-parse debian/latest)" "$DEBIAN_BRANCH_COMMIT_ID_BEFORE" \
  "Debian branch rollback"
assert_equal "$(git branch --show-current)" "$DEBIAN_BRANCH" "Branch after rollback"
if git show-ref --verify --quiet refs/tags/upstream/5.9 || \
   git show-ref --verify --quiet refs/tags/upstream/test-extra
then
  fail "Rollback left imported tags behind"
fi
if declare -p TAGS_TO_DELETE > /dev/null 2>&1
then
  fail "TAGS_TO_DELETE leaked into global scope"
fi
pass "Rollback deletes multiple tags, restores branches and keeps its array local"

echo "Success! All $TEST_NUMBER regression test groups passed."
