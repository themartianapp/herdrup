#!/usr/bin/env bash
set -euo pipefail
swift test --filter "ChatChartTests|ChatMarkdownTests|ChatMarkdownDirectiveTests|ReplySpeechTests"
