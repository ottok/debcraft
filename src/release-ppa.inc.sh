#!/bin/bash

# Delete first part from BASEIMAGE (e.g. 'debian:' form 'debian:sid') and map
# remaining release name into a Ubuntu series name
SERIES="$(get_ubuntu_equivalent_from_debian_release "${BASEIMAGE##*:}")"

# Newline to separate output from whatever preceded
echo

if [ -z "$DEBCRAFT_PPA" ] || [ -n "$DEBUG" ]
then
  log_info "No environment variable DEBCRAFT_PPA defined, skip upload to Launchpad"
  echo
  log_info "See $(clickable_link "help.launchpad.net/Packaging/PPA") on how anybody can sign"
  log_info "up for an account on Launchpad to build Debian/Ubuntu packages on"
  log_info "multiple architectures and release them in a personal repository."
  return # skip the rest of this file and return back to calling script
fi

# ppa:otto/ppa -> otto/ppa
PPA="${DEBCRAFT_PPA#*:}"
# otto/ppa -> otto
PPA_OWNER="${PPA%/*}"
# otto/ppa -> ppa
PPA_NAME="${PPA#*/}"

# Create PPA-specific subdirectory for isolated backport work (otto/ppa -> otto-ppa)
BPO_DIR="$RELEASE_DIR/${PPA//\//-}"

# Launchpad uploads depend on signed source package, thus can't be done inside a container
if ! command -v backportpackage > /dev/null
then
  log_error "No 'backportpackage' found, please install 'ubuntu-dev-tools'"
  exit 1
fi

if [ -n "$DEBCRAFT_YES" ]
then
  log_info "Upload to PPA '$DEBCRAFT_PPA' release '$SERIES' (auto-confirmed via --yes)"
else
  # Show waiting indicator as PPA upload requires user confirmation
  title_waiting "$ACTION $PACKAGE (PPA upload)"
  while true
  do
    read -r -p "Upload to PPA '$DEBCRAFT_PPA' release '$SERIES' [Y|n]?  " selection
    case $selection in
      ''|[Yy]*)
        log_info "Proceed with upload to PPA"
        break
        ;;
      [Nn]*)
        log_warn "Upload to PPA skipped"
        return # skip the rest of this file and return back to calling script
        # no break needed due to 'return' above
        ;;
      *)
        log_warn "Invalid selection. Please enter y or n."
        ;;
    esac
  done
fi

# Resume running animation after prompt. Intentionally done here and not at the
# end of this file: the title animation must not be restarted right before the
# script exits, as a title subshell killed immediately after it was started may
# still run the EXIT trap inherited from the main script
title_running "$ACTION $PACKAGE"

# Run backportpackage in the RELEASE_DIR
cd "$RELEASE_DIR" > /dev/null || (log_error "Unable to change directory to $RELEASE_DIR"; exit 1)

# There should be exactly one .dsc file in the release directory
DSC="$(find . -maxdepth 1 -name "*.dsc" -print -quit)"

# Create subdirectory and symlink orig tarballs to save space
mkdir -p "$BPO_DIR"
for orig in "$RELEASE_DIR"/*.orig.tar.*
do
  [ -f "$orig" ] || continue
  ln -s "$orig" "$BPO_DIR/"
done

# Always build locally first (without e.g. '--upload="ppa:otto/ppa"')
backportpackage --yes --dont-sign --release-pocket --destination="$SERIES" --suffix="~$BUILD_ID" --workdir="$BPO_DIR" "$PWD/$DSC" | tee -a "$BPO_DIR/backportpackage.log" 2>&1

# Find the backports generated .changes file (with '~bpo' in the name)
BPO_CHANGES_FILE=$(find "$BPO_DIR" -maxdepth 1 -name "*~bpo*_source.changes" -print -quit)

# Without the file, everything below (sed, debsign, dput) would misbehave, e.g.
# an interactive 'sed' reading from stdin, so stop here with a clear error
if [ -z "$BPO_CHANGES_FILE" ]
then
  log_error "Unable to find a backport .changes file in $BPO_DIR" \
            "as 'backportpackage' most likely failed, see $BPO_DIR/backportpackage.log"
  exit 1
fi

# Extract Debian revision e.g. "26.4.25-2" -> "2"
DEBIAN_REVISION="${DEBIAN_VERSION##*-}"

case "$DEBIAN_REVISION" in
  0*|1*)
    # Initial release starting with -1 (or .e.g -0ubuntu1) - keep orig.tar.*
    ;;
  *)
    # Follow-up release - remove orig.tar.*
    log_info "Detected revision -$DEBIAN_REVISION - uploading without orig.tar.* to save bandwidth"
    sed -i '/\.orig\.tar\./d' "$BPO_CHANGES_FILE"
    ;;
esac

# Re-sign the .changes file (always re-sign to ensure validity)
debsign --re-sign "$BPO_CHANGES_FILE" > "$RELEASE_DIR/debsign.log" 2>&1

dput "$DEBCRAFT_PPA" "$BPO_CHANGES_FILE" # | tee -a "$RELEASE_DIR/dput.log" 2>&1

# Move logs to release directory for persistence and cleanup subdirectory
mv "$BPO_DIR"/*.log "$RELEASE_DIR/" 2>/dev/null || true
rm -rf "$BPO_DIR"

PPA_URL="launchpad.net/~${PPA_OWNER}/+archive/ubuntu/${PPA_NAME}/+builds?build_text=&build_state=all"
log_info "Review build results at $(clickable_link "$PPA_URL")"

# Return to original directory where sources reside, and don't output anything
cd - > /dev/null || exit 1
