#!/usr/bin/env bash

# Sourced by the helper scripts in exe/ to work out which app the current
# directory belongs to.
#
# Sets APP to the app's name. When the current directory is inside a git
# worktree stored in <app>/.claude/worktrees/<name>, it also exports
# GOVUK_WORKTREE_<APP>=.claude/worktrees/<name> (with <APP> upper-cased and
# any characters other than letters and digits replaced by underscores, e.g.
# GOVUK_WORKTREE_PUBLISHING_API). The compose file for <app> uses that to run
# the app from the worktree instead of the main checkout. It's specific to the
# app so that its dependencies, which are other apps, are not affected.

if [[ "$PWD" =~ /([^/]+)/(\.claude/worktrees/[^/]+)(/|$) ]]; then
  APP="${BASH_REMATCH[1]}"
  worktree_var="GOVUK_WORKTREE_$(printf '%s' "$APP" | tr -c '[:alnum:]' _ | tr '[:lower:]' '[:upper:]')"
  export "$worktree_var=${BASH_REMATCH[2]}"
else
  APP="$(basename "$PWD")"
fi
