#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "::error::$1" >&2
  exit 1
}

check_code() {
  [[ $1 =~ ^[1-9][0-9]{0,9}$ ]] && (( $1 > 1 && $1 <= 2100000000 )) ||
    fail 'Invalid Android versionCode (expected 2..2100000000).'
}

case "${1:-}" in
  resolve)
    # Run creation time is shared across workflows and stays fixed on a rerun.
    created=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID" --jq '.created_at')
    [[ $created =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
      fail 'Missing GitHub workflow creation time.'
    timestamp=$(date -u -d "$created" +%s)
    # Seconds since 2025-01-01 UTC, below Android's versionCode limit until 2091.
    code=$((timestamp - 1735689600))
    check_code "$code"
    echo "ANDROID_VERSION_CODE=$code" >> "$GITHUB_ENV"
    ;;
  verify)
    check_code "$ANDROID_VERSION_CODE"
    [[ -n $VERSION && $VERSION != 0.0.0 ]] || fail 'Missing Android versionName.'
    aapt=$(printf '%s\n' "$ANDROID_HOME"/build-tools/*/aapt2 | sort -V | tail -1)
    [[ -x $aapt ]] || fail 'Android SDK Build Tools (aapt2) not found.'
    package=$("$aapt" dump badging "$2" | sed -n '/^package: /p')
    [[ $package == *" name='com.github.senarepo'"* &&
       $package == *" versionName='$VERSION'"* &&
       $package == *" versionCode='$ANDROID_VERSION_CODE'"* ]] ||
      fail "Expected com.github.senarepo $VERSION ($ANDROID_VERSION_CODE), got: $package"
    echo "Verified APK: com.github.senarepo $VERSION ($ANDROID_VERSION_CODE)"
    echo "version_code=$ANDROID_VERSION_CODE" >> "$GITHUB_OUTPUT"
    ;;
  publish)
    check_code "$ANDROID_VERSION_CODE"
    # Both publish jobs hold the same concurrency lock. Older APKs all used code 1.
    previous=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
      --jq '.[] | select(.draft == false) | .body // ""' |
      sed -nE 's/^<!-- android-version-code: ([0-9]+) -->[[:space:]]*$/\1/p' | sort -n | tail -1)
    if (( ANDROID_VERSION_CODE <= ${previous:-1} )); then
      fail "Android versionCode $ANDROID_VERSION_CODE is not newer than $previous. Start a new workflow run."
    fi
    printf '\n<!-- android-version-code: %s -->\n' "$ANDROID_VERSION_CODE" >> release_notes.md
    ;;
  *) fail 'Usage: android_version.sh resolve | verify <apk> | publish' ;;
esac
