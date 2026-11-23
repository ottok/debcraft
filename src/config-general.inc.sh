#!/bin/bash

# The build directories path is defaulted in debcraft.sh, before actions are
# dispatched, as 'prune' needs the path but must not create the directory
mkdir -p "$BUILD_DIRS_PATH"

# The actions 'update' and 'logs' never run a container, so don't require a
# container tool to be installed for them. The same applies to 'prune', but it
# is dispatched in debcraft.sh already before this file is sourced.
DEBCRAFT_USES_CONTAINER=true
if [ "$ACTION" == "update" ] || [ "$ACTION" == "logs" ]
then
  DEBCRAFT_USES_CONTAINER=false
fi

# If no explicit value, try to autodetect and default to Podman if both installed
if [ -z "$CONTAINER_CMD" ]
then
  if command -v podman > /dev/null
  then
    CONTAINER_CMD="podman"
  elif command -v docker > /dev/null
  then
    CONTAINER_CMD="docker"
  elif command -v distrobox-host-exec >/dev/null 2>&1 && distrobox-host-exec podman --version >/dev/null 2>&1
  then
    CONTAINER_CMD="distrobox-host-exec podman"
  elif command -v distrobox-host-exec >/dev/null 2>&1 && distrobox-host-exec docker --version >/dev/null 2>&1
  then
    CONTAINER_CMD="distrobox-host-exec docker"
  elif [ "$DEBCRAFT_USES_CONTAINER" == "false" ]
  then
    # No container tool is needed for actions that never run a container
    log_debug "No container tool found, but action '$ACTION' does not need one"
  else
    log_error "Either 'podman' or 'docker' must be available to use Debcraft"
    exit 1
  fi
fi

# Determine container type and customizations if needed. Actions that never run
# a container do not need any container tool, in which case CONTAINER_CMD stays
# empty and the detection below must be skipped.
CONTAINER_SUPPORTS_OVERLAYS=false
CONTAINER_TYPE=""
CONTAINER_RUN_ARGS=()
if [ -n "$CONTAINER_CMD" ]
then
  version=$(${CONTAINER_CMD} --version)
  if [[ $version =~ 'podman' ]]
  then
    CONTAINER_TYPE='podman'
    CONTAINER_RUN_ARGS=("--userns=keep-id")

    # Podman 4.3+ can mount a source directory as an overlay filesystem, which
    # allows building on a copy without actually copying anything. 4.3 is the
    # first version that can also run a container whose working directory is on
    # the overlay volume (https://github.com/containers/podman/issues/15789).
    # Overlay mounts only work for a local Podman that does not itself run
    # inside a container. DEBCRAFT_DISABLE_OVERLAY allows explicitly opting out,
    # which the test suite uses to also exercise the shared-clone fallback.
    CONTAINER_VERSION="$(echo "$version" | \
      grep --only-matching --extended-regexp '[0-9]+\.[0-9]+' | head --lines=1)"
    if [ -z "${DEBCRAFT_DISABLE_OVERLAY:-}" ] &&
       printf '4.3\n%s\n' "$CONTAINER_VERSION" | sort --version-sort --check=quiet &&
       [ -z "${container:-}" ] &&
       [ ! -e /.dockerenv ] && [ ! -e /run/.containerenv ]
    then
      CONTAINER_SUPPORTS_OVERLAYS=true
    fi
  elif [[ $version =~ 'Docker' ]]
  then
    CONTAINER_TYPE='docker'
    CONTAINER_RUN_ARGS=("--user=${UID}")
  else
    log_error "Invalid value in --container-command=$CONTAINER_CMD"
    exit 1
  fi
fi

# Check if both stdin (file descriptor 0) and stdout (file descriptor 1) are
# attached to a terminal in order to later decide if `--tty` can be used when
# launching containers. Without a terminal on stdin 'docker run --interactive
# --tty' refuses to start with "the input device is not a TTY". When running
# inside a CI system never try to attach a terminal.
#
# Every 'run' must use ${CONTAINER_CAN_HAVE_TTY:+--tty} and never a plain
# '--tty', as otherwise Debcraft breaks when run by CI systems that do regular
# bind-mount builds (e.g. Podman in GitHub Actions), cron jobs or scripts. This
# is enforced by 'make test-static' and tests/debcraft-regression-tests.sh.
if [ -t 0 ] && [ -t 1 ] && [ -z "${CI:-}" ]
then
  CONTAINER_CAN_HAVE_TTY=true
fi

# Environment variables to pass into the containers, in addition to all
# exported DEB_* variables, such as DEB_BUILD_OPTIONS, DEB_BUILD_PROFILES,
# DEB_BUILD_MAINT_OPTIONS, DEB_CFLAGS_APPEND and DEB_VENDOR, which are passed on
# so that anything dpkg-buildpackage honors on the host is also honored in the
# container. The names are listed on the host as Docker does not expand
# wildcards in '--env', while Podman does.
#
# DEBCRAFT_FULL_BUILD is the only DEBCRAFT_* variable needed inside a container:
# the builder and releaser scripts use it to decide whether to create a source
# package. All other DEBCRAFT_* variables are used only on the host, or are
# already applied when building the container image (DEBCRAFT_EXTRA_REPOSITORY),
# and are therefore intentionally not listed here.
#
# DEBUG is set by 'debcraft --debug' and enables the debug output of the scripts
# running inside the container.
CONTAINER_ENV_VARS=(
  DEBEMAIL
  DEBFULLNAME
  DEBCRAFT_FULL_BUILD
  DEBUG
)

# Build the corresponding --env arguments for variables that are set. This is
# called before each container run so that variables exported later, such as
# DEBCRAFT_FULL_BUILD, are included as well.
function add_container_env_args() {
  local env_var
  CONTAINER_ENV_ARGS=()
  for env_var in "${CONTAINER_ENV_VARS[@]}"
  do
    if [ -n "${!env_var+set}" ]
    then
      CONTAINER_ENV_ARGS+=("--env=$env_var")
    fi
  done
  while IFS= read -r env_var
  do
    CONTAINER_ENV_ARGS+=("--env=$env_var")
  done < <(compgen -e DEB_)
}

# Explicit exports
export CONTAINER_CMD
export CONTAINER_TYPE
export CONTAINER_RUN_ARGS
export CONTAINER_ENV_ARGS
export CONTAINER_CAN_HAVE_TTY
export CONTAINER_SUPPORTS_OVERLAYS
export DEBCRAFT_USES_CONTAINER
