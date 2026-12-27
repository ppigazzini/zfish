#!/usr/bin/env bash
# Hold every commit message since the rule got a gate to the form docs/writing.md states.
#
# The commit-msg hook reads a message before the commit exists; this reads those a clone without
# the hook let through, from the commit that added the gate on.
#
# Usage:  commit_lint.sh          # from anywhere in the repo; exit 0/1/2 as commit_lint.py's

set -u
cd "$(dirname "$0")/.." || exit 2
exec python3 tools/commit_lint.py
