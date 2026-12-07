#!/bin/bash

# Helper functions for 'debcraft update', kept separate so that the steps in
# update.inc.sh can be read from top to bottom. See the note at the top of
# update.inc.sh about this running outside the container.

# Roll back branches and delete tags to revert import
#
# @TODO: This should be smart enough to check the version string it sees in
# latest tag and commit contents to know if they actually should be rolled back
# or not
function revert_import() {
  log_info "Attempting to revert the changes done by 'debcraft update'"
  log_command git checkout "$UPSTREAM_BRANCH" \
  && log_command git tag -d "$(git tag --points-at)" \
  && log_command git reset --hard "$UPSTREAM_BRANCH_COMMIT_ID_BEFORE"

  if [ "$PRISTINE_TAR" = "True" ]
  then
    log_command git checkout pristine-tar \
    && log_command git reset --hard "$PRISTINE_TAR_COMMIT_ID_BEFORE"
  fi

  log_command git checkout "$DEBIAN_BRANCH" \
  && log_command git reset --hard "$DEBIAN_BRANCH_COMMIT_ID_BEFORE"

  log_info "Successfully reverted the changes done by 'debcraft update'"
}
