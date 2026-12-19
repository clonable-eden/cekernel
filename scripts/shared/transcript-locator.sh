#!/usr/bin/env bash
# transcript-locator.sh — Locate Claude Code conversation transcripts for post-mortem analysis
#
# Implements the Transcript Discovery Algorithm from ADR-0013.
# Centralizes path resolution so that changes to Claude Code's storage
# format can be absorbed in one place.
#
# Usage: source transcript-locator.sh
#
# Functions:
#   transcript_locate_worker <issue-number> [claude-home] [var-dir]
#     — Find Worker transcripts (and pre-ADR-0021 spawned Reviewers) by issue number
#     — Prefers the session UUID captured at spawn time (ADR-0016 Phase 1):
#       scans ${var-dir}/ipc/*/{type}-{N}.claude-session-id and resolves
#       <project>/<UUID>.jsonl directly; falls back to the issue glob when
#       no UUID is recorded or none resolves (e.g. degraded short-ID capture)
#     — Outputs one path per line to stdout
#     — Returns 1 if no transcripts found (error on stderr)
#
#   transcript_locate_orchestrator <session-id> [claude-home] [project-slug]
#     — Find Orchestrator transcripts by session ID
#     — Searches both direct JSONL (claude -p) and subagent paths (legacy)
#     — Outputs one path per line to stdout
#     — Returns 1 if no transcripts found (error on stderr)
#
#   transcript_locate_orchestrator_by_issue <issue-number> [var-dir] [claude-home] [project-slug]
#     — Find Orchestrator transcripts by issue number
#     — Scans ${var-dir}/ipc/*/{worker,reviewer}-{N}.spawned to find session IDs
#     — Falls back to scanning one project (project-slug, else the current
#       git repository's) for an orchestrator transcript whose launch prompt
#       lists the issue; this works after `orchctl gc` reclaimed the IPC
#       directory (#778)
#     — Outputs one path per line to stdout
#     — Returns 1 if no transcripts found (the reason on stderr)
#
#   transcript_locate_reviewer <issue-number> [var-dir] [claude-home] [project-slug]
#     — Find Reviewer subagent transcripts by issue number (#770)
#     — Looks under <project>/<orchestrator UUID>/subagents/ for a
#       *.meta.json whose agentType contains "reviewer" and a transcript
#       whose "Review PR #<pr> for issue #<N>" prompt names the issue
#       (the prompt format agents/orchestrator.md prescribes; changing
#       that format breaks this match); falls back to scanning the
#       subagents/ dirs of one project (project-slug, else the current
#       git repository's)
#     — Outputs one path per line to stdout
#     — Returns 1 if no transcripts found (error on stderr)
#
# Claude Code transcript locations (as of ADR-0013):
#   Worker/Reviewer: ~/.claude/projects/*-issue-{number}-*/*.jsonl
#   Reviewer (subagent, ADR-0021): ~/.claude/projects/<project>/<orchestrator UUID>/subagents/agent-*.jsonl
#   Orchestrator (claude -p):  ~/.claude/projects/<project>/<session-id>.jsonl
#   Orchestrator (legacy):     ~/.claude/projects/<project>/<session-id>/subagents/*.jsonl

# transcript_locate_worker <issue-number> [claude-home] [var-dir]
# Finds Worker/Reviewer transcripts matching the issue number.
# Workers and Reviewers run in worktrees named .worktrees/issue/{N}-{slug}/
# (see CLAUDE.md "Worktree Naming" for the full convention).
#
# Strategy 1 (deterministic, ADR-0016 Phase 1 / #528): headless spawns
# persist the captured session UUID to
# ${var-dir}/ipc/*/{type}-{N}.claude-session-id (survives cleanup, like
# .spawned files). Each UUID resolves the transcript file directly:
# <projects>/<worktree-slug>/<UUID>.jsonl.
#
# Strategy 2 (fallback): Claude Code maps worktree paths to project
# directories by replacing / with -, so the glob *-issue-{N}-* matches any
# worktree for a given issue number. Used when no UUID is recorded or none
# resolves (degraded short-ID capture, pre-v2 sessions).
transcript_locate_worker() {
  local issue_number="${1:?Usage: transcript_locate_worker <issue-number> [claude-home] [var-dir]}"
  local claude_home="${2:-${HOME}/.claude}"
  local var_dir="${3:-${CEKERNEL_VAR_DIR:-$HOME/.local/var/cekernel}}"

  # Validate issue number is numeric
  if ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
    echo "transcript_locate_worker: issue number must be numeric: ${issue_number}" >&2
    return 1
  fi

  local projects_dir="${claude_home}/projects"
  local found=0

  # Strategy 1: direct lookup via captured session UUIDs
  while IFS= read -r -d '' uuid_file; do
    local uuid
    uuid=$(cat "$uuid_file" 2>/dev/null | tr -d '[:space:]')
    [[ -n "$uuid" ]] || continue
    while IFS= read -r -d '' file; do
      echo "$file"
      found=$((found + 1))
    done < <(find "$projects_dir" -maxdepth 2 -name "${uuid}.jsonl" \
      -not -path "*/subagents/*" -print0 2>/dev/null | sort -z)
  done < <(find "${var_dir}/ipc" -maxdepth 2 -name "*-${issue_number}.claude-session-id" \
    -not -name "orchestrator.claude-session-id" -print0 2>/dev/null | sort -z)

  if [[ "$found" -gt 0 ]]; then
    return 0
  fi

  # Strategy 2 — glob: *-issue-{number}-* matches worktree project directories
  # e.g., -Users-alice-git-repo--worktrees-issue-42-feat-add-widget
  # Use nullglob behavior via find to avoid literal glob in output
  while IFS= read -r -d '' file; do
    echo "$file"
    found=$((found + 1))
  done < <(find "${projects_dir}" -path "*-issue-${issue_number}-*/*.jsonl" -not -path "*/subagents/*" -print0 2>/dev/null | sort -z)

  if [[ "$found" -eq 0 ]]; then
    echo "No Worker/Reviewer transcripts found for issue #${issue_number}" >&2
    return 1
  fi
}

# transcript_locate_orchestrator <session-id> [claude-home] [project-slug]
# Finds Orchestrator transcripts for a given session.
# Searches two paths (claude -p model first, then legacy subagent model):
#   1. Direct JSONL: ~/.claude/projects/<project>/<session-id>.jsonl
#   2. Subagent JSONL: ~/.claude/projects/<project>/<session-id>/subagents/*.jsonl
transcript_locate_orchestrator() {
  local session_id="${1:?Usage: transcript_locate_orchestrator <session-id> [claude-home] [project-slug]}"
  local claude_home="${2:-${HOME}/.claude}"
  local project_slug="${3:-}"

  local projects_dir="${claude_home}/projects"
  local found=0

  local search_base
  if [[ -n "$project_slug" ]]; then
    search_base="${projects_dir}/${project_slug}"
  else
    search_base="${projects_dir}"
  fi

  # Strategy 1 (claude -p model): Direct session JSONL file
  # claude -p creates <project>/<session-id>.jsonl as the top-level transcript
  while IFS= read -r -d '' file; do
    echo "$file"
    found=$((found + 1))
  done < <(find "$search_base" -maxdepth 2 -name "${session_id}.jsonl" -not -path "*/subagents/*" -print0 2>/dev/null | sort -z)

  # Strategy 2 (legacy subagent model): Subagent JSONL files
  # Old model stored at <project>/<parent-session>/subagents/*.jsonl
  while IFS= read -r -d '' file; do
    echo "$file"
    found=$((found + 1))
  done < <(find "$search_base" -path "*/${session_id}/subagents/*.jsonl" -print0 2>/dev/null | sort -z)

  if [[ "$found" -eq 0 ]]; then
    echo "No Orchestrator transcripts found for session ${session_id}" >&2
    return 1
  fi
}

# _transcript_orchestrator_for_issue <project-dir> <issue-number>
# Prints each top-level transcript in <project-dir> that is an Orchestrator's
# and whose launch prompt lists <issue-number>. A transcript is an
# Orchestrator's when its first line's agentSetting ends in "orchestrator"
# (matches the plugin-namespaced "cekernel:orchestrator" too):
#   {"type":"agent-setting","agentSetting":"orchestrator",...}
# The issue comes from the first "Process the following issues: #N title,
# #M title, ..." line, the prompt format skills/references/orchestrator-launch.md
# prescribes (changing that format breaks this match). Only the number that
# starts a list item counts, so a "#N" inside another issue's title does not.
# Returns 1 when none is found.
_transcript_orchestrator_for_issue() {
  local project_dir="$1" issue_number="$2" found=0 jsonl
  while IFS= read -r -d '' jsonl; do
    head -1 "$jsonl" 2>/dev/null | grep -q '"agentSetting" *: *"[^"]*orchestrator"' || continue
    # The prompt is JSON-encoded, so its first line ends at a literal \n
    grep -m1 'Process the following issues: ' "$jsonl" 2>/dev/null \
      | sed -e 's/.*Process the following issues: //' -e 's/\\n.*//' \
      | grep -Eq "(^|, )#${issue_number}([^0-9]|\$)" || continue
    echo "$jsonl"
    found=$((found + 1))
  done < <(find "$project_dir" -maxdepth 1 -name "*.jsonl" -print0 2>/dev/null | sort -z)

  [[ "$found" -gt 0 ]]
}

# _transcript_current_repo_slug
# Prints the Claude Code project slug of the current git repository's main
# checkout (worktrees map to it). Claude Code maps every non-alphanumeric
# character of the path to "-". Returns 1 outside a git repository.
_transcript_current_repo_slug() {
  local common_dir
  common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  (cd "$(dirname "$common_dir")" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
}

# _transcript_derive_main_project_slug <issue-number> <projects-dir>
# Derives the main project slug from worker project directories.
# Worker projects follow the pattern: <main-slug>--worktrees-issue-{N}-{slug}
# (Claude Code converts both / and . to - so /.worktrees/ becomes --worktrees-)
# Splits at --worktrees- to extract the main project slug.
# Returns the slug to stdout, or returns 1 if not derivable.
_transcript_derive_main_project_slug() {
  local issue_number="${1:?Usage: _transcript_derive_main_project_slug <issue-number> <projects-dir>}"
  local projects_dir="$2"

  # Find worker project directories matching the issue number
  local worker_dir
  worker_dir=$(find "$projects_dir" -maxdepth 1 -type d -name "*-issue-${issue_number}-*" -print 2>/dev/null | head -1)

  if [[ -z "$worker_dir" ]]; then
    return 1
  fi

  local worker_slug
  worker_slug=$(basename "$worker_dir")
  # Split at --worktrees- to get main project slug
  # Claude Code converts every non-alphanumeric character (/ and . included)
  # to -, so .worktrees/ becomes --worktrees-
  local main_slug="${worker_slug%%--worktrees-*}"

  if [[ "$main_slug" == "$worker_slug" ]]; then
    # Pattern didn't match (no --worktrees- found)
    return 1
  fi

  echo "$main_slug"
}

# transcript_locate_orchestrator_by_issue <issue-number> [var-dir] [claude-home] [project-slug]
# Finds Orchestrator transcripts for an issue.
# spawn.sh creates {agent-type}-{N}.spawned in the IPC directory on successful spawn.
# This function scans ${var-dir}/ipc/*/{worker,reviewer}-{N}.spawned to discover
# which session(s) handled the given issue, then locates orchestrator transcripts
# for those sessions.
#
# Three search strategies (tried in order, short-circuits on first success):
#   1. Legacy (subagent model): Pass session ID to transcript_locate_orchestrator
#      which searches <project>/<session>/subagents/*.jsonl
#   2. UUID lookup: Read orchestrator.claude-session-id from the session's IPC dir
#      to get the Claude Code UUID, then find <project>/<UUID>.jsonl directly
#   3. Prompt scan (#778): scan one project for orchestrator transcripts whose
#      launch prompt lists the issue. Needs no IPC record, so it still works
#      after `orchctl gc` reclaimed the session's IPC directory. Issue numbers
#      repeat across repositories, so the scan stays inside one project:
#      project-slug if given, else the current git repository's. With
#      neither, the scan is skipped rather than widened.
transcript_locate_orchestrator_by_issue() {
  local issue_number="${1:?Usage: transcript_locate_orchestrator_by_issue <issue-number> [var-dir] [claude-home] [project-slug]}"
  local var_dir="${2:-${CEKERNEL_VAR_DIR:-$HOME/.local/var/cekernel}}"
  local claude_home="${3:-${HOME}/.claude}"
  local project_slug="${4:-}"

  # Validate issue number is numeric
  if ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
    echo "transcript_locate_orchestrator_by_issue: issue number must be numeric: ${issue_number}" >&2
    return 1
  fi

  local projects_dir="${claude_home}/projects"
  local ipc_base="${var_dir}/ipc"

  # Scan for .spawned files matching the issue number
  # Pattern: ${ipc_base}/*/{worker,reviewer}-{issue_number}.spawned
  local seen_file
  seen_file=$(mktemp /tmp/cekernel-seen-sessions.XXXXXX)
  local uuid_file
  uuid_file=$(mktemp /tmp/cekernel-orch-uuids.XXXXXX)
  local found_spawned=0

  while IFS= read -r -d '' spawned_file; do
    found_spawned=$((found_spawned + 1))
    # Extract session ID from path: .../ipc/{session-id}/{type}-{N}.spawned
    local session_dir
    session_dir=$(dirname "$spawned_file")
    local session_id
    session_id=$(basename "$session_dir")
    # Deduplicate sessions (multiple agent types for same issue in same session)
    if ! grep -qxF "$session_id" "$seen_file" 2>/dev/null; then
      echo "$session_id" >> "$seen_file"
    fi
    # Collect Claude Code UUID from orchestrator.claude-session-id if present
    local orch_uuid_file="${session_dir}/orchestrator.claude-session-id"
    if [[ -f "$orch_uuid_file" ]]; then
      local orch_uuid
      orch_uuid=$(cat "$orch_uuid_file" 2>/dev/null | tr -d '[:space:]')
      if [[ -n "$orch_uuid" ]] && ! grep -qxF "$orch_uuid" "$uuid_file" 2>/dev/null; then
        echo "$orch_uuid" >> "$uuid_file"
      fi
    fi
  done < <(find "$ipc_base" -maxdepth 2 \( -name "worker-${issue_number}.spawned" -o -name "reviewer-${issue_number}.spawned" \) -print0 2>/dev/null)

  # Strategy 1: Pass session IDs to transcript_locate_orchestrator
  # (handles both direct JSONL and legacy subagent paths)
  local any_found=0
  while IFS= read -r session_id; do
    if transcript_locate_orchestrator "$session_id" "$claude_home" "$project_slug" 2>/dev/null; then
      any_found=1
    fi
  done < "$seen_file"

  rm -f "$seen_file"

  # Strategy 2: UUID-based direct lookup via orchestrator.claude-session-id
  # When orchestrator.claude-session-id exists, read the Claude Code UUID
  # and find <project>/<UUID>.jsonl directly (O(1) instead of scanning all files)
  if [[ "$any_found" -eq 0 ]] && [[ -s "$uuid_file" ]]; then
    local main_slug="$project_slug"
    if [[ -z "$main_slug" ]]; then
      main_slug=$(_transcript_derive_main_project_slug "$issue_number" "$projects_dir") || true
    fi

    if [[ -n "$main_slug" ]]; then
      local main_project_dir="${projects_dir}/${main_slug}"
      while IFS= read -r orch_uuid; do
        local uuid_jsonl="${main_project_dir}/${orch_uuid}.jsonl"
        if [[ -f "$uuid_jsonl" ]]; then
          echo "$uuid_jsonl"
          any_found=1
        fi
      done < "$uuid_file"
    fi
  fi

  rm -f "$uuid_file"

  # Strategy 3: prompt scan of one project
  local ipc_reason scan_reason=""
  if [[ "$found_spawned" -eq 0 ]]; then
    ipc_reason="no .spawned record under ${ipc_base} (reclaimed by orchctl gc?)"
  else
    ipc_reason="the sessions recorded under ${ipc_base} resolve to no transcript"
  fi

  if [[ "$any_found" -eq 0 ]]; then
    local scan_slug="$project_slug"
    if [[ -z "$scan_slug" ]]; then
      scan_slug=$(_transcript_current_repo_slug) || true
    fi

    if [[ -z "$scan_slug" ]]; then
      scan_reason="project unknown (no project-slug, not in a git repository), prompt scan skipped"
    elif [[ ! -d "${projects_dir}/${scan_slug}" ]]; then
      scan_reason="no project dir ${projects_dir}/${scan_slug}, prompt scan skipped"
    elif _transcript_orchestrator_for_issue "${projects_dir}/${scan_slug}" "$issue_number"; then
      any_found=1
    else
      scan_reason="no orchestrator transcript in ${projects_dir}/${scan_slug} lists the issue in its prompt"
    fi
  fi

  if [[ "$any_found" -eq 0 ]]; then
    echo "No Orchestrator transcripts found for issue #${issue_number}: ${ipc_reason}; ${scan_reason}" >&2
    return 1
  fi
}

# _transcript_reviewer_in_dir <subagents-dir> <issue-number>
# Prints each Reviewer subagent transcript in <subagents-dir> whose task
# prompt names <issue-number>. A transcript is a Reviewer's when its
# sibling agent-<id>.meta.json has an agentType containing "reviewer"
# (matches the plugin-namespaced "cekernel:reviewer" too). The issue comes
# from the first "Review PR #<pr> for issue #<N>" line, the prompt format
# orchestrator.md prescribes. Returns 1 when none is found.
_transcript_reviewer_in_dir() {
  local dir="$1" issue_number="$2" found=0 meta jsonl
  # find, not a glob: this file is sourced, possibly by zsh, where an
  # unmatched glob is an error
  while IFS= read -r -d '' meta; do
    grep -q '"agentType" *: *"[^"]*reviewer' "$meta" || continue
    jsonl="${meta%.meta.json}.jsonl"
    [[ -f "$jsonl" ]] || continue
    grep -m1 'Review PR #' "$jsonl" | grep -Eq "for issue #${issue_number}([^0-9]|\$)" || continue
    echo "$jsonl"
    found=$((found + 1))
  done < <(find "$dir" -maxdepth 1 -name '*.meta.json' -print0 2>/dev/null | sort -z)
  [[ "$found" -gt 0 ]]
}

# transcript_locate_reviewer <issue-number> [var-dir] [claude-home] [project-slug]
# Finds Reviewer transcripts for an issue. The Reviewer is an Orchestrator
# subagent (ADR-0012 Amendment 2, ADR-0021), so its transcript is stored
# under <projects>/<project>/<orchestrator UUID>/subagents/ (#770).
#
# Strategy 1: Orchestrator UUIDs from orchestrator.claude-session-id in the
#   IPC sessions that spawned a Worker for the issue (worker-N.spawned).
# Strategy 2 (fallback): every <projects>/<project-slug>/*/subagents/
#   directory — used when no UUID is recorded (e.g. gc removed it) or none
#   resolves. Issue numbers repeat across repositories, so the scan stays
#   inside one project: project-slug if given, else the slug of the current
#   git repository's main checkout (worktrees map to it). With neither, the
#   scan is skipped rather than widened. Unlike
#   _transcript_derive_main_project_slug, this does not need a Worker
#   worktree's project dir, which may be gone or never created.
#
# Outputs one path per line. Returns 1 if none is found (error on stderr).
transcript_locate_reviewer() {
  local issue_number="${1:?Usage: transcript_locate_reviewer <issue-number> [var-dir] [claude-home] [project-slug]}"
  local var_dir="${2:-${CEKERNEL_VAR_DIR:-$HOME/.local/var/cekernel}}"
  local claude_home="${3:-${HOME}/.claude}"
  local project_slug="${4:-}"

  if ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
    echo "transcript_locate_reviewer: issue number must be numeric: ${issue_number}" >&2
    return 1
  fi

  local projects_dir="${claude_home}/projects"
  local any_found=0 spawned uuid dir uuids_seen=""

  # Strategy 1: subagent dirs of the Orchestrators that ran this issue
  while IFS= read -r -d '' spawned; do
    uuid=$(cat "$(dirname "$spawned")/orchestrator.claude-session-id" 2>/dev/null | tr -d '[:space:]') || true
    [[ -n "$uuid" ]] || continue
    case " $uuids_seen " in *" $uuid "*) continue ;; esac
    uuids_seen="$uuids_seen $uuid"
    while IFS= read -r -d '' dir; do
      _transcript_reviewer_in_dir "$dir" "$issue_number" && any_found=1
    done < <(find "$projects_dir" -mindepth 3 -maxdepth 3 -type d -path "*/${uuid}/subagents" -print0 2>/dev/null)
  done < <(find "${var_dir}/ipc" -maxdepth 2 -name "worker-${issue_number}.spawned" -print0 2>/dev/null)

  # Strategy 2: scan the subagent dirs of one project
  if [[ "$any_found" -eq 0 ]]; then
    if [[ -z "$project_slug" ]]; then
      local common_dir
      if common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
        # Claude Code maps every non-alphanumeric character to "-"
        project_slug=$(cd "$(dirname "$common_dir")" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
      fi
    fi
    if [[ -n "$project_slug" && -d "${projects_dir}/${project_slug}" ]]; then
      while IFS= read -r -d '' dir; do
        _transcript_reviewer_in_dir "$dir" "$issue_number" && any_found=1
      done < <(find "${projects_dir}/${project_slug}" -mindepth 2 -maxdepth 2 -type d -name subagents -print0 2>/dev/null | sort -z)
    elif [[ -z "$project_slug" ]]; then
      echo "transcript_locate_reviewer: project unknown (no project-slug, not in a git repository); skipped the subagent scan" >&2
    else
      echo "transcript_locate_reviewer: no project dir ${projects_dir}/${project_slug}; skipped the subagent scan" >&2
    fi
  fi

  if [[ "$any_found" -eq 0 ]]; then
    echo "No Reviewer transcripts found for issue #${issue_number}" >&2
    return 1
  fi
}
