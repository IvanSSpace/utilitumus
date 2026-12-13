#!/bin/bash
# Изолированные проверки этапов 1–2 HUB_INTEGRATION.md:
# реестр, координаты 1x/2x, зум/отмена/экспорт, автомат ⌃↩/⌘↩, два репорта Микшера, перезапуск, диск и потеря ответа.
source "$(dirname "$0")/lib/check-limit.sh"
set -euo pipefail
cd "$(dirname "$0")/.."

TARGET="arm64-apple-macos$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/report-integration-check.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT

KIT_FILES=()
while IFS= read -r f; do KIT_FILES+=("$f"); done < <(find Sources/Kit -name '*.swift' | LC_ALL=C sort)

swiftc -parse-as-library -target "$TARGET" -D KIT_TEST_DEFAULTS \
  -o "$OUT/ReportIntegrationCheck" \
  Tests/ReportIntegrationCheck.swift \
  "${KIT_FILES[@]}" \
  -framework SwiftUI -framework AppKit

KIT_STAND_WINDOW_HIDDEN=1 KIT_TEST_SUITE="local.utilitumus.test.reports.$$" \
UTILITUMUS_REPORTS_DIR="$OUT/reports-data" \
  "$OUT/ReportIntegrationCheck"
