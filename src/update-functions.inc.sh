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
  local -a TAGS_TO_DELETE

  log_info "Attempting to revert the changes done by 'debcraft update'"
  log_command git checkout "$UPSTREAM_BRANCH" \
  && mapfile -t TAGS_TO_DELETE < <(git tag --points-at) \
  && if [ "${#TAGS_TO_DELETE[@]}" -gt 0 ]
  then
    log_command git tag -d "${TAGS_TO_DELETE[@]}"
  fi \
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

# Convert a Debian version into a git tag name using the same format and
# sanitation rules (e.g. ':' -> '%', '~' -> '_') as git-buildpackage itself
function debian_version_to_tag() {
  python3 -c 'import sys; from gbp.deb.git import DebianGitRepository as R; print(R.version_to_tag(sys.argv[1], sys.argv[2]))' \
    "$(gbp config import-orig.debian-tag)" "$1"
}

# Print which series of uploads a Debian version belongs to, following the
# version conventions of the Debian archive: backports (e.g. 1.2-3~bpo12+1),
# stable and security updates (e.g. 1.2-3+deb12u1 or 1.2-3~deb12u1) and
# experimental (e.g. 1.2-3~exp1). Prints nothing for regular uploads.
function debian_version_series() {
  if [[ "$1" =~ [~+]bpo([0-9]+) ]]
  then
    echo "bpo${BASH_REMATCH[1]}"
  elif [[ "$1" =~ [~+]deb([0-9]+)u[0-9] ]]
  then
    echo "deb${BASH_REMATCH[1]}u"
  elif [[ "$1" =~ ~exp ]]
  then
    echo "exp"
  fi
}

# Download a file from snapshot.debian.org, where files are addressed by their
# SHA-1 hash, which also allows verifying them
function download_snapshot_file() {
  curl --fail --silent --show-error --output "$2" "https://snapshot.debian.org/file/$1" &&
    sha1sum --check --quiet <<< "$1  $2"
}

# Ensure the git history includes all uploads to Debian, such as non-maintainer
# uploads (NMUs) that were never pushed to the packaging git repository, so that
# the new upstream version is not imported on top of an outdated base.
#
# Uses the snapshot.debian.org API directly with curl and jq instead of debsnap
# and dpkg as this runs outside the container (see note at top of file).
function import_missing_debian_uploads() {
  local snapshot_url="https://snapshot.debian.org"
  local changelog_headers top_distribution base_version base_series base_tag version
  local found_base_version="" snapshot_versions
  local missing_versions=()

  # Parse versions and distributions from the changelog entry header lines,
  # e.g. 'entr (5.8-1) unstable; urgency=medium', without dpkg-parsechangelog
  changelog_headers="$(
    git show "$DEBIAN_BRANCH:debian/changelog" |
      sed -nE 's/^[^ ]+ \(([^)]+)\) ([^;]+);.*/\1 \2/p'
  )"
  top_distribution="$(head -n 1 <<< "$changelog_headers" | cut -d ' ' -f 2)"

  # Use the most recent released version as the base, as an UNRELEASED entry
  # at the top of the changelog was never uploaded
  if [ "$top_distribution" = "UNRELEASED" ]
  then
    base_version="$(sed -n 2p <<< "$changelog_headers" | cut -d ' ' -f 1)"
  else
    base_version="$(head -n 1 <<< "$changelog_headers" | cut -d ' ' -f 1)"
  fi
  log_debug_var base_version

  if [ -z "$base_version" ]
  then
    log_debug "No released version found in debian/changelog, nothing to compare to"
    return 0
  fi

  log_info "Checking snapshot.debian.org for uploads newer than $base_version" \
           "that are missing from git branch '$DEBIAN_BRANCH'"

  if ! snapshot_versions="$(
    curl --fail --silent --show-error "$snapshot_url/mr/package/$SOURCE_PACKAGE_NAME/" |
      jq --raw-output '.result[].version'
  )"
  then
    log_warn "Unable to list versions of '$SOURCE_PACKAGE_NAME' on" \
             "snapshot.debian.org, skipping check for uploads missing from git history"
    return 0
  fi

  # Snapshot.debian.org lists versions newest first, so everything listed before
  # the base version is newer, which avoids the need for 'dpkg --compare-versions'
  base_series="$(debian_version_series "$base_version")"
  while IFS= read -r version
  do
    if [ "$version" = "$base_version" ]
    then
      found_base_version=1
      break
    fi
    # Snapshot.debian.org lists the uploads to all suites, so skip those that
    # were not based on what this branch has, e.g. uploads to stable updates or
    # backports when the branch tracks unstable, or the other way around
    if [ "$(debian_version_series "$version")" != "$base_series" ]
    then
      log_debug "Version $version is an upload to another suite, skipping"
      continue
    fi
    if git show-ref --verify --quiet "refs/tags/$(debian_version_to_tag "$version")"
    then
      log_debug "Version $version already imported"
      continue
    fi
    # Prepend to have oldest first
    missing_versions=("$version" "${missing_versions[@]}")
  done <<< "$snapshot_versions"

  if [ -z "$found_base_version" ]
  then
    log_info "Version $base_version not found on snapshot.debian.org (not" \
             "uploaded to Debian, or not archived yet), skipping check for" \
             "uploads missing from git history"
    return 0
  fi

  if [ "${#missing_versions[@]}" -eq 0 ]
  then
    log_info "Git branch '$DEBIAN_BRANCH' is up-to-date with uploads to Debian"
    return 0
  fi

  log_warn "Found uploads to Debian that are missing from git history:" \
           "${missing_versions[*]}"

  # Importing a source package replaces the branch contents with the uploaded
  # sources, so it is only safe if the branch is exactly at the latest release.
  # Otherwise the git history and the Debian archive have diverged, and the
  # only safe option is to stop and let the user roll back first.
  base_tag="$(debian_version_to_tag "$base_version")"
  if ! git rev-parse --quiet --verify "refs/tags/$base_tag" > /dev/null
  then
    log_error "Unable to verify that git branch '$DEBIAN_BRANCH' matches the" \
              "Debian archive, as there is no git tag '$base_tag' for the" \
              "latest release $base_version. Tag the commit that was uploaded" \
              "as $base_version and run 'debcraft update' again:"
    echo "  git tag $base_tag <commit>"
    echo
    exit 1
  fi

  if [ "$(git rev-parse "$base_tag^{commit}")" != "$(git rev-parse "$DEBIAN_BRANCH")" ]
  then
    log_error "The Debian archive has diverged from git: it has uploads" \
              "${missing_versions[*]} that are not in git branch" \
              "'$DEBIAN_BRANCH', while the branch already has new commits after" \
              "the latest release $base_version (git tag '$base_tag'). Git must" \
              "first be updated to match the Debian archive, and only then can" \
              "new commits be added on top. Nothing was imported, as importing" \
              "now would silently revert those commits."
    echo
    log_info "Set the new commits aside, roll back '$DEBIAN_BRANCH' to the" \
             "latest release, and run 'debcraft update' again to bring git up" \
             "to date with the Debian archive:"
    echo "  git branch temp/$DEBIAN_BRANCH $DEBIAN_BRANCH"
    echo "  git checkout $DEBIAN_BRANCH"
    echo "  git reset --hard $base_tag"
    echo "  debcraft update"
    echo
    log_info "Then re-apply the new commits on top of the imported uploads," \
             "for example with:"
    echo "  git cherry-pick $base_tag..temp/$DEBIAN_BRANCH"
    echo
    log_info "If the new commits were already pushed, rolling back requires" \
             "a force push of '$DEBIAN_BRANCH'."
    exit 1
  fi

  local download_dir dsc_name dsc_hash hash name
  download_dir="$(mktemp -d)"

  for version in "${missing_versions[@]}"
  do
    log_info "Downloading $SOURCE_PACKAGE_NAME $version from snapshot.debian.org"

    # Snapshot.debian.org lists for each file all the names its contents were
    # ever archived with, which can include names not related to this upload.
    # Therefore only look up the .dsc, which has a name that is known in
    # advance (without the epoch), and get the names of the other files from it.
    dsc_name="${SOURCE_PACKAGE_NAME}_${version#*:}.dsc"
    if ! dsc_hash="$(
      curl --fail --silent --show-error "$snapshot_url/mr/package/$SOURCE_PACKAGE_NAME/$version/srcfiles?fileinfo=1" |
        jq --raw-output --arg name "$dsc_name" \
          'first(.fileinfo | to_entries[] | select(any(.value[]; .name == $name)) | .key)'
    )" || [ -z "$dsc_hash" ]
    then
      rm -rf "$download_dir"
      log_error "Failed to find $dsc_name of $SOURCE_PACKAGE_NAME $version on snapshot.debian.org"
      exit 1
    fi

    if ! download_snapshot_file "$dsc_hash" "$download_dir/$dsc_name"
    then
      rm -rf "$download_dir"
      log_error "Failed to download $dsc_name of $SOURCE_PACKAGE_NAME $version from snapshot.debian.org"
      exit 1
    fi

    # The .dsc lists the SHA-1 hashes and names of the files it consists of
    while read -r hash name
    do
      # Consecutive versions often share the same upstream tarball
      if [ -f "$download_dir/$name" ]
      then
        continue
      fi
      if ! download_snapshot_file "$hash" "$download_dir/$name"
      then
        rm -rf "$download_dir"
        log_error "Failed to download $name of $SOURCE_PACKAGE_NAME $version from snapshot.debian.org"
        exit 1
      fi
    done < <(
      awk '/^Checksums-Sha1:/ {found=1; next} /^[^ ]/ {found=0} found {print $1, $3}' \
        "$download_dir/$dsc_name"
    )
  done

  # Unlike the rest of 'debcraft update', which reads the 'import-orig' section
  # of debian/gbp.conf, 'gbp import-dscs' reads the 'import-dsc' section, so
  # pass the branches, tag formats and use of pristine-tar explicitly to import
  # into the same branches and with the same tags that are used everywhere else
  local import_args=(
    --debian-branch="$DEBIAN_BRANCH"
    --upstream-branch="$UPSTREAM_BRANCH"
    --debian-tag="$(gbp config import-orig.debian-tag)"
    --upstream-tag="$(gbp config import-orig.upstream-tag)"
  )
  if [ "$PRISTINE_TAR" = "True" ]
  then
    import_args+=(--pristine-tar)
  else
    import_args+=(--no-pristine-tar)
  fi

  # Import all at once as 'gbp import-dscs' sorts them by version
  if ! log_command gbp import-dscs "${import_args[@]}" "$download_dir"/*.dsc
  then
    rm -rf "$download_dir"
    log_error "Failed to import uploads missing from git history, please" \
              "inspect and import them manually"
    exit 1
  fi
  rm -rf "$download_dir"

  # The imported uploads are kept even if the upstream import is reverted
  DEBIAN_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse --short "$DEBIAN_BRANCH")"
  UPSTREAM_BRANCH_COMMIT_ID_BEFORE="$(git rev-parse --short "$UPSTREAM_BRANCH")"
  if [ "$PRISTINE_TAR" = "True" ]
  then
    PRISTINE_TAR_COMMIT_ID_BEFORE="$(git rev-parse --short pristine-tar)"
  fi

  log_info "Imported to git branch '$DEBIAN_BRANCH': ${missing_versions[*]}"
}
