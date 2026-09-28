#!/bin/bash

# NOTE: Unlike most Debcraft commands, 'debcraft update' runs directly on the
# host and NOT inside a container, as it needs to operate on the user's own git
# repository, remotes, credentials and editor. As it relies on git-buildpackage
# and other Debian tooling, it only works on Debian or a Debian derivative such
# as Ubuntu with git-buildpackage installed, which is checked for below.

# stop on any unhandled error
set -e

# @TODO: pipefail not in POSIX
set -o pipefail

# Helper functions used by the steps below
# shellcheck source=src/update-functions.inc.sh
source "$DEBCRAFT_LIB_DIR/update-functions.inc.sh"

if ! command -V gbp > /dev/null 2>&1
then
  log_error "The command 'debcraft update' runs outside the container and can" \
            "only be used on Debian or a Debian derivative such as Ubuntu with" \
            "'git-buildpackage' installed"
  exit 1
fi

log_info "Checking this Debian source package and git repository is compatible with automatic updates"

# Validate package tracker in git
if [ ! -d .git ]
then
  log_error "Unable to proceed as this package does not seem to be in git" \
            "version control and using git-buildpackage would can't work"
  exit 1
fi

# Validate that package actually can have an upstream and is not a native package
if ! grep --quiet -F "3.0 (quilt)" debian/source/format
then
  log_error "Unable to proceed as the source package format does not match '3.0 (quilt)':"
  tail --verbose debian/source/format
  exit 1
fi

# Validate that package is maintained on Salsa so a Merge Request can be submitted
VCS_GIT="$(grep --only-matching --max-count=1 --perl "Vcs-Git: \K.*" debian/control)" || true
log_debug_var VCS_GIT

if [ -z "$VCS_GIT" ]
then
  log_error "Package must be maintained in git and have a Vcs-Git field so" \
            "that a Merge Request can be submitted to update the package"
  exit 1
fi

# Check if a remote exists with url https://salsa.. and don't fail it not found
VCS_GIT_ORIGIN_NAME="$(git remote --verbose | grep --max-count=1 -F "$VCS_GIT")" || true
if [ -z "$VCS_GIT_ORIGIN_NAME" ]
then
  # Try again with the SSH URL variant
  VCS_GIT_SSH="${VCS_GIT/https:\/\/salsa.debian.org\//git@salsa.debian.org:}"
  VCS_GIT_ORIGIN_NAME="$(git remote --verbose | grep --max-count=1 -F "$VCS_GIT_SSH" | cut -f 1)" || true
fi

if [ -z "$VCS_GIT_ORIGIN_NAME" ]
then
  log_error "Unable to find a git origin that points to the packaging on" \
            "Salsa, Debian's GitLab instance, at the Vcs-Git URL" \
            "'$VCS_GIT' in debian/control. Current git remotes are:"
  git remote --verbose
  exit 1
fi

# Validate that upstreamvcs exists
UPSTREAMVCS_GIT="$(git remote get-url upstreamvcs 2> /dev/null)" || true
if [ -z "$UPSTREAMVCS_GIT" ]
then
  log_info "No git remote with the name 'upstreamvcs' found, attempting to" \
           "add it using debian/upstream/metadata"
  UPSTREAMVCS_URL="$(grep --only-matching --max-count=1 --perl "Repository: \K.*" debian/upstream/metadata)" || true
  log_debug_var UPSTREAMVCS_URL

  if [ -z "$UPSTREAMVCS_URL" ]
  then
    log_error "Unable to proceed there is no git remote with the name" \
              "'upstreamvcs' which git-buildpackage would expect to fetch from"
    exit 1
  fi

  log_info "Add git remote 'upstreamvcs' $UPSTREAMVCS_URL"
  git remote add upstreamvcs "$UPSTREAMVCS_URL"
  # @TODO: Ideally upstreamvcs would be added with only the `-t main` or
  # equivalent to have only the main development branch tracked to avoid
  # pullning in miscellaneous extra branches and commits
fi

# Validate that a git-buildpackage config exists
if [ ! -f debian/gbp.conf ]
then
  log_error "Unable to proceed as this package (or branch) lacks a debian/gbp.conf" \
            "and doing operations on packages that don't have explicit git-buildpackage" \
            "is too risky. For an example of a gbp.conf file, see e.g." \
            "$(clickable_link "salsa.debian.org/debian/dh-make/-/blob/master/lib/debian/gbp.conf.ex")"
  exit 1
fi

ensure_git_identity

# Used in commands below
SOURCE_PACKAGE_NAME=$(head -n 1 debian/changelog | cut -d ' ' -f 1)

# Used in revert_import() and commands below
DEBIAN_BRANCH="$(gbp config import-orig.debian-branch)"
log_debug_var DEBIAN_BRANCH
UPSTREAM_BRANCH="$(gbp config import-orig.upstream-branch)"
log_debug_var UPSTREAM_BRANCH
PRISTINE_TAR="$(gbp config import-orig.pristine-tar)"
log_debug_var PRISTINE_TAR

log_info "Ensuring local git checkout is up-to-date with git remote '$VCS_GIT'"

# Make sure latest commits are fetched from the official vcs-git location
# The remote is only needed for this command, so remove any left over from a
# previous run first to keep this idempotent and recover from a failed run that
# never got to the cleanup below (e.g. Ctrl+C during 'gbp pull')
git remote remove vcs-git > /dev/null 2>&1 || true
git remote add vcs-git "$VCS_GIT"
# Always clean up the temporary remote, also if 'gbp pull' fails
if ! log_command gbp pull --track-missing vcs-git
then
  git remote remove vcs-git > /dev/null 2>&1 || true
  exit 1
fi
git remote remove vcs-git

# @TODO: If git-buildpackage adds support for fetching with URL, the above could
# be replaced with simply:
#   gbp pull --track-missing "$VCS_GIT"

# @TODO: Maybe we should not use gbp pull at all, but something custom instead
# that would make sure sure that local git is neither behind _nor_ ahead the
# canonical packaging git repository, and offer to automatically reset local
# branches to match remote if diverged.

# Validate that the branches git-buildpackage is configured to use exist. This
# is done only after 'gbp pull --track-missing' as it creates local branches
# for any that exist only on the remote.
GBP_BRANCHES=("$DEBIAN_BRANCH" "$UPSTREAM_BRANCH")
[ "$PRISTINE_TAR" = "True" ] && GBP_BRANCHES+=(pristine-tar)
for branch in "${GBP_BRANCHES[@]}"
do
  if ! git rev-parse --quiet --verify "refs/heads/$branch" > /dev/null
  then
    log_error "Unable to proceed as git branch '$branch' configured in" \
              "debian/gbp.conf (or git-buildpackage defaults) does not exist" \
              "locally nor on the remote '$VCS_GIT'. Update debian/gbp.conf to" \
              "match the actual branch names. Current branches are:"
    git branch --all --list
    exit 1
  fi
done

# Used in revert_import() to roll back to the state after 'gbp pull'
DEBIAN_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse --short "$DEBIAN_BRANCH")"
log_debug_var DEBIAN_BRANCH_COMMIT_ID_BEFORE
UPSTREAM_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse --short "$UPSTREAM_BRANCH")"
log_debug_var UPSTREAM_BRANCH_COMMIT_ID_BEFORE
if [ "$PRISTINE_TAR" = "True" ]
then
  PRISTINE_TAR_COMMIT_ID_BEFORE="$(git rev-parse --short pristine-tar)"
  log_debug_var PRISTINE_TAR_COMMIT_ID_BEFORE
fi

# @TODO: To be able to submit MR the package must be on Salsa, but pushing could
# also be done from a fork

log_info "Fetching upstream git tags from $(git remote get-url upstreamvcs) to" \
         "see if there are new release tags"
# Use `--tags` to fetch all tags, as by default git only fetches the tags that
# point to commits on the fetched branches, which would miss releases tagged on
# a branch that is not tracked. However, `--tags` would also override any
# `tagOpt` and tag fetch refspecs the user configured for the remote to limit
# which tags get fetched, so don't use it if there is such configuration.
#
# @TODO: Decide if fetching all tags by default is the right trade-off, as it
# also brings in the tags unrelated to releases that many upstreams have. An
# alternative could be to fetch only the tags that match the upstream release
# tag format (e.g. 'upstream-vcs-tag' in debian/gbp.conf), or to drop `--tags`
# completely and rely on git following the tags of the fetched branches.
UPSTREAMVCS_FETCH_ARGS=(--tags)
if [ -n "$(git config --get remote.upstreamvcs.tagOpt)" ] ||
   git config --get-all remote.upstreamvcs.fetch | grep --quiet 'refs/tags/'
then
  log_debug "Remote upstreamvcs has custom tag fetch settings, not using '--tags'"
  UPSTREAMVCS_FETCH_ARGS=()
fi
# Use `--verbose` so there is always some output, capture stderr as `--verbose`
# seems to use it, and `tail` to avoid too much output
log_command_cap_output git fetch upstreamvcs "${UPSTREAMVCS_FETCH_ARGS[@]}" --verbose

# @TODO: If Debian packaging stored upstream OpenPGP or SSH keys, the next step
# after fetching tags would be to run `git verify-tag`

# 'gbp import-dscs' may require an upstream-vcs-tag for an upload missing from
# git, so import from the Debian archive only after fetching upstream tags.
import_missing_debian_uploads

# Remove Salsa URL and .git extension, and urlencode slash with '%2F' to get the Salsa project name
SALSA_PROJECT_API_NAME="${VCS_GIT#https://salsa.debian.org/}"
SALSA_PROJECT_API_NAME="${SALSA_PROJECT_API_NAME%.git}"
SALSA_PROJECT_API_NAME="${SALSA_PROJECT_API_NAME//\//%2F}"

# Looking up open Merge Requests is a convenience, so it requires 'curl' and
# 'jq' which are not hard dependencies of debcraft. Without them, or if the
# host is offline, skip the lookup instead of aborting the entire update.
if command -v curl > /dev/null && command -v jq > /dev/null
then
  # Intentional: a failed request must simply result in no Merge Requests shown
  OPEN_MRS="$(curl -sL --max-time 10 "https://salsa.debian.org/api/v4/projects/$SALSA_PROJECT_API_NAME/merge_requests?state=opened" | jq -r '.[] | "\t\u001b]8;;\(.web_url)\u001b\\MR!\(.iid)\t\(.title)\u001b]8;;\u001b\\"')" || OPEN_MRS=""
else
  log_debug "'curl' and/or 'jq' not available, skipping open Merge Request lookup"
  OPEN_MRS=""
fi

if [ -n "$OPEN_MRS" ]
then
  log_info "This project has open Merge Requests that should probably be reviewed first:"
  echo "$OPEN_MRS"
  echo
  title_waiting "$ACTION $PACKAGE (merge requests pending)"
  read -r -p "Press Ctrl+C to abort and attend Merge Requests, or press enter to proceed"
fi

# Resume running animation after prompt
title_running "$ACTION $PACKAGE"

# Update watch file format to uscan v5 if it hasn't been done yet, and if doing
# a new release into Debian unstable
if [ -f debian/watch ] && [ "$DEBIAN_BRANCH" == "debian/latest" ] && ! grep -q "Version: 5" debian/watch
then
  # Check if uscan is available and devscripts version is new enough
  if command -V uscan > /dev/null 2>&1 && \
     dpkg --compare-versions "$(dpkg-query -W -f='${Version}' devscripts 2>/dev/null)" ge "2.25.18"
  then
    log_info "Updating debian/watch to uscan v5 format"
    uscan --update-watchfile || true  # Ignore exit code as warnings are not failures

    # Convert GitHub template format to preferred format with Dist URL
    if [ -n "$(git diff --name-only debian/watch)" ]
    then
      if grep -q "^Template: Github$" debian/watch
      then
        log_info "Convert debian/watch to preferred GitHub template syntax and fix spelling"
        # Fix Template case and replace Owner/Project with Dist URL
        sed -i \
          -e 's/^Template: Github$/Template: GitHub/' \
          -e '/^Owner: /{N;s/^Owner: \(.*\)\nProject: \(.*\)$/Dist: https:\/\/github.com\/\1\/\2/}' \
          debian/watch
      fi
    fi

    if [ -n "$(git diff --name-only debian/watch)" ]
    then
      git add debian/watch
      git commit -m "Update d/watch to use uscan v5 format"
    else
      log_error "Updating debian/watch failed, please complete it manually"
      exit 1
    fi
  else
    log_debug "uscan not available or devscripts version too old for v5 format update"
  fi
else
  log_debug "Skip v5 format update: no watch file or already using v5"
fi

log_info "Run 'gbp import-orig --uscan' to import new upstream version (if found)"
IMPORT_ORIG_EXIT_CODE=0
echo "++ gbp import-orig --uscan --no-interactive --postimport=dch -v %(version)s 'New upstream release'"
gbp import-orig --uscan --no-interactive --postimport="dch -v %(version)s 'New upstream release'" || IMPORT_ORIG_EXIT_CODE=$?
if [ "$IMPORT_ORIG_EXIT_CODE" -eq 4 ]
then
  log_info "Upstream is already up to date, no further update is needed"
  exit 0
elif [ "$IMPORT_ORIG_EXIT_CODE" -ne 0 ]
then
  log_error "Command returned exit code: $IMPORT_ORIG_EXIT_CODE"
  exit "$IMPORT_ORIG_EXIT_CODE"
fi

# @TODO: Note that if upstream was already imported to the git repository, but
# `debcraft update` is run on some other branch, `uscan` won't find anything and
# `import-ref` should be run instead, with as known upstream release tag, e.g.:
#   gbp import-ref --upstream-version=10.11.14 --no-sign-tags --no-interactive --postimport="dch -v %(version)s # 'New upstream release'"

# @TODO: If git-buildpackage didn't sign the tags automatically, one would need
# to run something along this to re-tag with signatures:
#   git tag --force --sign --message="$(git tag --list --format='%(contents:subject)' upstream/26.4.24)" upstream/26.4.24 upstream/latest

log_info "Pre-populate debian/changelog with appropriate update and launch" \
         "editor for proof-reading and tweaking"
# Note that this will use whatever user has configured as their preferred 'sensible-editor'
log_command gbp dch --ignore-branch --distribution=UNRELEASED --spawn-editor=always --commit --commit-msg="Update changelog and refresh patches after %(version)s import" -- debian

# Remove Debian revision from `%(version)s` to have pure upstream version in commit message
message=$(git log -1 --pretty=%s)
message="${message/ [0-9]*:/ }"  # Remove epoch (e.g., " 1:") while preserving context
message="${message//-[0-9]* / }"  # Remove Debian revision (e.g., "-0ubuntu1") while keeping following word separated
git commit --amend --no-edit --message="$message"

log_info "Rebase debian/patches/* on this new upstream version"
log_command gbp pq import --force --time-machine=10

# Perform rebase with safeguard
if ! git rebase -
then
    # Failure path - instruct user to use separate shell session
    log_warn "Patch rebase failed due to conflicts"
    echo
    log_info "You must resolve these conflicts in a SEPARATE shell session before 'debcraft update' can proceed"
    echo
    echo "  1. Open a NEW shell session / terminal window"
    echo "  2. Ensure you are in directory $(pwd)"
    echo "  3. To start resolving the merge conflict, run:"
    echo "       git mergetool"
    echo "  4. After exiting the merge tool, run:"
    echo "       git rebase --continue"
    echo "  5. Repeat steps 3-4 until you see 'Successfully rebased and updated'"
    echo "  6. Return to THIS session when rebase is complete and press Enter to continue"
    echo

    title_waiting "$ACTION $PACKAGE (rebase complete)"
    while true
    do
        read -r -p "Press [Enter] to continue after rebase, or type [a]bort to revert all changes: " choice

        case $choice in
            '')
                # Verify rebase actually completed successfully
                if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]
                then
                    log_warn "Rebase appears to still be in progress! Please ensure you completed the rebase in the other shell."
                    echo
                else
                    break
                fi
                ;;
            [aA])
                log_info "Aborting update and cleaning up..."

                # Abort rebase if still in progress
                if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]
                then
                    git rebase --abort
                fi

                # Drop patch-queue branch
                gbp pq drop 2>/dev/null || true

                # Revert entire import
                revert_import
                exit 1
                ;;
            *)
                log_warn "Invalid input. Press [Enter] after rebase, or type 'a' to abort."
                ;;
        esac
    done
fi

# Resume running animation after rebase prompt
title_running "$ACTION $PACKAGE"

# Verify we're on the patch-queue branch and export patches
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [[ "$CURRENT_BRANCH" == patch-queue/* ]]
then
    log_command gbp pq export --drop
    log_command git commit --amend --all --no-edit
else
    log_error "Unexpected branch state: '$CURRENT_BRANCH' not a patch-queue branch."
    revert_import
    exit 1
fi

echo
log_info "Please review the result of the import using 'gitk --all &' or similar command/tool"
echo

title_waiting "$ACTION $PACKAGE (import complete)"
while true
do
  read -r -p "Was the new upstream version import successful and should the result be [k]ept, or reverted [K|r]?  " selection
  case $selection in
    ''|[Kk]*)
      echo
      IMPORT_BRANCH_NAME="next/$(git branch --show-current)"
      log_info "Run the following commands to have the import on a new branch" \
              "and publish it for review in your project fork on Salsa:"
      echo "  git checkout -B $IMPORT_BRANCH_NAME"
      echo "  git checkout $DEBIAN_BRANCH && git reset --hard $DEBIAN_BRANCH_COMMIT_ID_BEFORE"
      echo "  git checkout $IMPORT_BRANCH_NAME"
      echo "  git push --set-upstream <fork> $IMPORT_BRANCH_NAME"
      echo "  gbp push --debian-tag='' <fork>"
      echo
      log_info "Once all changes are done and approved, merge to Debian branch" \
               "and finalize changelog for upload:"
      echo "  git checkout $DEBIAN_BRANCH"
      echo "  git merge $IMPORT_BRANCH_NAME"
      echo "  gbp dch --release --commit -- debian"
      echo "  debcraft release"
      echo
      log_info "Before releasing, remember to review the list of open bug" \
               "reports in Debian in case any of them was fixed by the new" \
               "upstream version, or if any should be fixed in Debian" \
               "proceeding with this release:"
      echo "  querybts --buglist --source $SOURCE_PACKAGE_NAME | sort -h"
      echo
      break
      ;;
    [Rr]*)
      echo
      log_warn "Reverting upstream import!"
      revert_import
      break
      ;;
    *)
      log_warn "Invalid selection. Please enter (k)eep or (r)revert."
      ;;
  esac
done
