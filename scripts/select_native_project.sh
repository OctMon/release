#!/usr/bin/env bash
set -euo pipefail

# Add each alias here and to the options of its supported workflows.
project="$1"
case "$project" in
  ftm) ;;
  *) echo "Unknown native project alias: $1" >&2; exit 1 ;;
esac

case "$2" in
  ios) variable=NATIVE_PROJECT ;;
  android) variable=NATIVE_ANDROID_PROJECT ;;
  *) echo "Unknown platform: $2" >&2; exit 1 ;;
esac

printf '%s=%s\n' "$variable" "$project" >> "$GITHUB_ENV"
printf 'repo_secret=%s_REPO\n' "$(printf '%s_%s' "$project" "$2" | tr '[:lower:]' '[:upper:]')" >> "$GITHUB_OUTPUT"
