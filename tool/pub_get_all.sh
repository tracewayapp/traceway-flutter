#!/usr/bin/env bash
# Resolves the dependencies of every package `flutter analyze` at the root
# reads: the SDK, the video add-on and the field-test apps. A package
# without its own is full of unresolved imports, and the analysis fails.
# The tests on a pull request, the release workflows and publish.sh all run
# this, so a package added here is resolved wherever the analysis runs.
set -euo pipefail

cd "$(dirname "$0")/.."

flutter pub get
for package in \
  packages/traceway_video \
  fieldtest/fieldmart_ui \
  fieldtest/app_off \
  fieldtest/app_sdk; do
  (cd "$package" && flutter pub get)
done
