#!/bin/bash

log_info "Starting interactive autopkgtest run in container for source package at $PWD"
log_info "If the test fails, investigate it and end session by typing 'exit' or press Ctrl+D."

# Use the most recent build that still has its .deb files. A build directory
# keeps its .buildinfo after 'debcraft prune' deleted its .deb files, and
# without packages autopkgtest has nothing to test.
PREVIOUS_BUILD_DIR=""
for dir in "${PREVIOUS_SUCCESSFUL_BUILD_DIRS[@]}"
do
  if [ -n "$(find "$dir" -maxdepth 1 -name '*.deb' -print -quit 2>/dev/null)" ]
  then
    PREVIOUS_BUILD_DIR="$dir"
    break
  fi
done

if [ -n "$PREVIOUS_BUILD_DIR" ]
then
  log_info "Previous build was in $PREVIOUS_BUILD_DIR"

  # Warn if binaries are older than latest git commit
  latest_commit_time=$(git log -1 --format=%ct 2>/dev/null)
  newest_deb_time=$(find "$PREVIOUS_BUILD_DIR" -name '*.deb' -printf '%T@\n' 2>/dev/null | sort -rn | head -1 | cut -d. -f1)

  if [ -n "$latest_commit_time" ] && [ -n "$newest_deb_time" ] && [ "$latest_commit_time" -gt "$newest_deb_time" ]
  then
    log_warn "Latest git commit is newer than built binaries"
    log_warn "Binaries built: $(date -d @"$newest_deb_time" '+%Y-%m-%d %H:%M:%S')"
    log_warn "Latest commit:  $(date -d @"$latest_commit_time" '+%Y-%m-%d %H:%M:%S')"
    log_warn "Run 'debcraft build' to test current code"
    echo
    read -r -p "Press Ctrl+C to abort, or press enter to proceed with test"
  fi

  EXTRA_CONTAINER_MOUNTS=" --volume=$PREVIOUS_BUILD_DIR:/debcraft/previous-build $EXTRA_CONTAINER_MOUNTS"
elif [ -n "${PREVIOUS_SUCCESSFUL_BUILD_DIRS[0]}" ]
then
  log_error "No .deb files in previous builds, perhaps pruned. Run 'debcraft build' first."
  exit 1
else
  log_error "No previous build found. Running autopkgtest requires packages to exist first."
  exit 1
fi

# Create the temporary directory only after the checks above that may exit
SHELL_DIR="$(mktemp -d)"

# Ensure directories exist before they are mounted
mkdir --parents "$CACHE_DIR" "$BUILD_DIR/source"

# Note use of RELEASE directory, *not* BUILD
if [ -n "${PREVIOUS_SUCCESSFUL_RELEASE_DIRS[0]}" ]
then
  log_info "Previous release was in ${PREVIOUS_SUCCESSFUL_RELEASE_DIRS[0]}"
  EXTRA_CONTAINER_MOUNTS=" --volume=${PREVIOUS_SUCCESSFUL_RELEASE_DIRS[0]}:/debcraft/previous-release $EXTRA_CONTAINER_MOUNTS"
fi

if [ -n "$DEBUG" ]
then
  set -x
fi

# See build.inc.sh for explanation of container run parameters
add_container_env_args
# shellcheck disable=SC2086
$CONTAINER_CMD run \
    --name="$CONTAINER" \
    --interactive \
    ${CONTAINER_CAN_HAVE_TTY:+--tty} \
    --rm \
    --shm-size=1G \
    --cap-add SYS_PTRACE \
    --volume="$CACHE_DIR":/debcraft/cache \
    --volume="$SHELL_DIR":/debcraft \
    $EXTRA_CONTAINER_MOUNTS \
    --volume="${SOURCE_DIR:=$PWD}":/debcraft/source \
    --workdir=/debcraft/source \
    "${CONTAINER_ENV_ARGS[@]}" \
    "$CONTAINER" \
    /debcraft-tester.sh \
    || FAILURE="true"

# NOTE! Intentionally omit $CONTAINER_RUN_ARGS as this container should run as
# root so user can install/upgrade tools.

# Regardless if running with `--debug` and if `set -x` was set or not, always
# turn it off now and in a way that does not print extra `++` prefixed lines
{ set +x; } 2>/dev/null

log_info "Test output saved to $PREVIOUS_BUILD_DIR/test.log"

# If the container returned an error code, stop here after cleanup completed
if [ -n "$FAILURE" ]
then
  log_error "Test failed! Please read the output above carefully"
  rm --recursive --force "$SHELL_DIR"
  exit 1
fi

rm --recursive --force "$SHELL_DIR"

log_info "Test passed!"
