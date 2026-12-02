#!/usr/bin/env bash
# Fails (exit 1) when code CrossBar removed or renamed comes back. Prints each matching line.
# Usage: script/check_removed.sh
set -uo pipefail
cd "$(dirname "$0")/.."

patterns='PostHog|Telemetry|CLIProxy|HubTunnel|HubKeyVault|ProxyConfig|APIKeyV1|LayoutV1|DevelopmentDataMode|DemoFactory|openusage|ProviderKind\.cursor|CursorUsage|CopilotUsage|OpenRouterUsage|ZAIUsage|PriorityDashboardView|PriorityShareCard|PriorityBoardList'

# check_removed.sh itself lists the patterns, so it is not scanned.
if grep -rniE "$patterns" Sources Tests script Package.swift --exclude=check_removed.sh; then
  echo "check_removed: removed identifiers found" >&2
  exit 1
fi
echo "check_removed: clean"
