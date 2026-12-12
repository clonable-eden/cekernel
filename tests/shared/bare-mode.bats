#!/usr/bin/env bats
# bare-mode.bats — bats-core tests for scripts/shared/bare-mode.sh
#
# Covers CEKERNEL_FALLBACK_MODEL → --fallback-model flag building (#529)
# and conditional --bare on auth availability (ADR-0016 Amendment 1, #574):
# a bare-compatible auth path (ANTHROPIC_API_KEY or CEKERNEL_CLAUDE_SETTINGS)
# keeps --bare; otherwise --bare is dropped (OAuth/keychain auth) with a
# one-line stderr notice, while context injection (--plugin-dir/--add-dir)
# is preserved.
# Also covers bare_mode_preflight (hard gate for cron/at).

load '../helpers/assertions'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  BARE_SCRIPT="${CEKERNEL_DIR}/scripts/shared/bare-mode.sh"
}

@test "bare_mode_prepare adds --fallback-model when CEKERNEL_FALLBACK_MODEL is set" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS; export CEKERNEL_FALLBACK_MODEL='claude-haiku-4-5-20251001'; source '${BARE_SCRIPT}'; bare_mode_prepare; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  assert_match "argv pairs flag with model" "--fallback-model claude-haiku-4-5-20251001" "$output"
}

@test "bare_mode_prepare omits --fallback-model when CEKERNEL_FALLBACK_MODEL is unset" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; source '${BARE_SCRIPT}'; bare_mode_prepare; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  if [[ "$output" == *"--fallback-model"* ]]; then
    echo "FAIL: --fallback-model must not appear when unset: ${output}" >&2
    return 1
  fi
}

@test "bare_mode_prepare omits --fallback-model when CEKERNEL_FALLBACK_MODEL is empty" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS; export CEKERNEL_FALLBACK_MODEL=''; source '${BARE_SCRIPT}'; bare_mode_prepare; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  if [[ "$output" == *"--fallback-model"* ]]; then
    echo "FAIL: --fallback-model must not appear when empty: ${output}" >&2
    return 1
  fi
}

@test "bare_mode_flags embeds --fallback-model for generated runners" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS; export CEKERNEL_FALLBACK_MODEL='test-model'; source '${BARE_SCRIPT}'; bare_mode_flags"
  assert_eq "flags exits 0" "0" "$status"
  assert_match "flags string pairs flag with model" "--fallback-model test-model" "$output"
}

# ── Conditional --bare on auth availability (ADR-0016 Amendment 1, #574) ──

@test "bare_mode_prepare includes --bare when ANTHROPIC_API_KEY is set" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; export ANTHROPIC_API_KEY='test-key'; source '${BARE_SCRIPT}'; bare_mode_prepare; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  assert_match "argv has --bare" "--bare" "$output"
}

@test "bare_mode_prepare includes --bare when CEKERNEL_CLAUDE_SETTINGS is set" {
  local settings="${BATS_TEST_TMPDIR}/settings.json"
  echo '{}' > "$settings"
  run bash -c "unset ANTHROPIC_API_KEY CEKERNEL_FALLBACK_MODEL; export CEKERNEL_CLAUDE_SETTINGS='${settings}'; source '${BARE_SCRIPT}'; bare_mode_prepare; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  assert_match "argv has --bare" "--bare" "$output"
  assert_match "argv has --settings" "--settings ${settings}" "$output"
}

@test "bare_mode_prepare drops --bare without bare-compatible auth" {
  run bash -c "unset ANTHROPIC_API_KEY CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; source '${BARE_SCRIPT}'; bare_mode_prepare 2>/dev/null; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  if [[ "$output" == *"--bare"* ]]; then
    echo "FAIL: --bare must not appear without API-key auth: ${output}" >&2
    return 1
  fi
}

@test "bare_mode_prepare keeps context injection without bare-compatible auth" {
  local ctx="${BATS_TEST_TMPDIR}/ctx"
  mkdir -p "$ctx"
  run bash -c "unset ANTHROPIC_API_KEY CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; source '${BARE_SCRIPT}'; bare_mode_prepare '${ctx}' 2>/dev/null; printf '%s ' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "prepare exits 0" "0" "$status"
  assert_match "argv keeps --plugin-dir" "--plugin-dir ${CEKERNEL_DIR}" "$output"
  assert_match "argv keeps --add-dir" "--add-dir ${ctx}" "$output"
}

@test "bare_mode_prepare emits a one-line stderr notice without bare-compatible auth" {
  run bash -c "unset ANTHROPIC_API_KEY CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; source '${BARE_SCRIPT}'; bare_mode_prepare 2>&1 >/dev/null"
  assert_eq "prepare exits 0" "0" "$status"
  assert_match "notice mentions bare mode disabled" "bare mode disabled" "$output"
}

@test "bare_mode_prepare emits no notice when bare-compatible auth exists" {
  run bash -c "unset CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; export ANTHROPIC_API_KEY='test-key'; source '${BARE_SCRIPT}'; bare_mode_prepare 2>&1 >/dev/null"
  assert_eq "prepare exits 0" "0" "$status"
  assert_eq "stderr is silent (Rule of Silence)" "" "$output"
}

@test "bare_mode_flags excludes --bare and keeps notice out of the flag string" {
  local flags
  flags=$(bash -c "unset ANTHROPIC_API_KEY CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL; source '${BARE_SCRIPT}'; bare_mode_flags" 2>/dev/null)
  if [[ "$flags" == *"--bare"* ]]; then
    echo "FAIL: --bare must not appear without API-key auth: ${flags}" >&2
    return 1
  fi
  if [[ "$flags" == *"notice"* ]]; then
    echo "FAIL: stderr notice leaked into the flag string: ${flags}" >&2
    return 1
  fi
  assert_match "flags string keeps --plugin-dir" "--plugin-dir ${CEKERNEL_DIR}" "$flags"
}

# ── bare_mode_preflight (hard gate for cron/at scheduled path) ──

@test "bare_mode_preflight fails without any bare-compatible auth" {
  run bash -c "unset ANTHROPIC_API_KEY CEKERNEL_CLAUDE_SETTINGS; source '${BARE_SCRIPT}'; bare_mode_preflight 2>/dev/null"
  assert_eq "preflight exits 1" "1" "$status"
}

@test "bare_mode_preflight passes with ANTHROPIC_API_KEY" {
  run bash -c "export ANTHROPIC_API_KEY='test-key'; unset CEKERNEL_CLAUDE_SETTINGS; source '${BARE_SCRIPT}'; bare_mode_preflight"
  assert_eq "preflight exits 0" "0" "$status"
}

@test "bare_mode_preflight passes with CEKERNEL_CLAUDE_SETTINGS" {
  local settings="${BATS_TEST_TMPDIR}/settings.json"
  echo '{}' > "$settings"
  run bash -c "unset ANTHROPIC_API_KEY; export CEKERNEL_CLAUDE_SETTINGS='${settings}'; source '${BARE_SCRIPT}'; bare_mode_preflight"
  assert_eq "preflight exits 0" "0" "$status"
}

@test "bare_mode_preflight fails when CEKERNEL_CLAUDE_SETTINGS points to missing file" {
  run bash -c "unset ANTHROPIC_API_KEY; export CEKERNEL_CLAUDE_SETTINGS='/tmp/no-such-settings-$$.json'; source '${BARE_SCRIPT}'; bare_mode_preflight 2>/dev/null"
  assert_eq "preflight exits 1" "1" "$status"
}

# ── bare_mode_add_env: session env via one merged --settings (#702, #729) ──
# A --bg session inherits the daemon's env, so session env travels in the
# settings `env` key; a second --settings replaces the first, so exactly one
# merged settings file must remain in CEKERNEL_BARE_FLAGS.

# run_add_env <settings-src|""> <out> <KEY=VALUE>... — prints one flag per line
run_add_env() {
  local src="$1"; shift
  local setup="unset ANTHROPIC_API_KEY CEKERNEL_FALLBACK_MODEL CEKERNEL_CLAUDE_SETTINGS"
  [[ -n "$src" ]] && setup="unset ANTHROPIC_API_KEY CEKERNEL_FALLBACK_MODEL; export CEKERNEL_CLAUDE_SETTINGS='${src}'"
  local args="" a
  for a in "$@"; do args+=" '${a}'"; done
  run bash -c "${setup}; umask 022; source '${BARE_SCRIPT}'; bare_mode_prepare /ctx 2>/dev/null; bare_mode_add_env${args} || exit \$?; printf '%s\n' \"\${CEKERNEL_BARE_FLAGS[@]}\""
}

settings_values() { printf '%s\n' "$output" | awk 'prev == "--settings" {print} {prev = $0}'; }

@test "bare_mode_add_env appends one --settings carrying the env without user settings" {
  local out="${BATS_TEST_TMPDIR}/merged.json"
  run_add_env "" "$out" FOO=1 BAR=two
  assert_eq "exit status" "0" "$status"
  assert_eq "single --settings is the merged file" "$out" "$(settings_values)"
  assert_eq "FOO" "1" "$(jq -r '.env.FOO' "$out")"
  assert_eq "BAR" "two" "$(jq -r '.env.BAR' "$out")"
  assert_eq "context flags kept" "--plugin-dir" "$(printf '%s\n' "$output" | head -1)"
  assert_eq "--add-dir kept" "1" "$(printf '%s\n' "$output" | grep -cx -- '--add-dir')"
}

@test "bare_mode_add_env replaces the user --settings with a merged copy" {
  local src="${BATS_TEST_TMPDIR}/user.json" out="${BATS_TEST_TMPDIR}/merged.json"
  printf '%s\n' '{"apiKeyHelper":"/bin/echo k","env":{"KEEP":"y","FOO":"old"}}' > "$src"
  run_add_env "$src" "$out" FOO=new
  assert_eq "exit status" "0" "$status"
  assert_eq "single --settings is the merged file" "$out" "$(settings_values)"
  assert_eq "--bare kept" "--bare" "$(printf '%s\n' "$output" | head -1)"
  assert_eq "apiKeyHelper kept" "/bin/echo k" "$(jq -r '.apiKeyHelper' "$out")"
  assert_eq "user env kept" "y" "$(jq -r '.env.KEEP' "$out")"
  assert_eq "added env wins" "new" "$(jq -r '.env.FOO' "$out")"
  assert_eq "user file untouched" '{"apiKeyHelper":"/bin/echo k","env":{"KEEP":"y","FOO":"old"}}' "$(cat "$src")"
}

@test "bare_mode_add_env writes the merged file owner-only" {
  local out="${BATS_TEST_TMPDIR}/merged.json"
  printf '{}' > "$out"; chmod 644 "$out"
  run_add_env "" "$out" FOO=1
  assert_eq "exit status" "0" "$status"
  assert_eq "mode" "600" "$(stat -c '%a' "$out" 2>/dev/null || stat -f '%Lp' "$out")"
}

@test "bare_mode_add_env fails when CEKERNEL_CLAUDE_SETTINGS is missing or not a JSON object" {
  local out="${BATS_TEST_TMPDIR}/merged.json"
  run_add_env "${BATS_TEST_TMPDIR}/nope.json" "$out" FOO=1
  assert_eq "missing file fails" "1" "$status"
  printf '%s\n' '[1]' > "${BATS_TEST_TMPDIR}/arr.json"
  run_add_env "${BATS_TEST_TMPDIR}/arr.json" "$out" FOO=1
  assert_eq "non-object fails" "1" "$status"
}

@test "bare_mode_add_env rejects an argument that is not KEY=VALUE" {
  run_add_env "" "${BATS_TEST_TMPDIR}/merged.json" NOEQUALS
  assert_eq "exit status" "1" "$status"
}

@test "bare_mode_add_env keeps flags that follow the replaced --settings" {
  local src="${BATS_TEST_TMPDIR}/user.json" out="${BATS_TEST_TMPDIR}/merged.json"
  printf '%s\n' '{}' > "$src"
  run bash -c "unset ANTHROPIC_API_KEY; export CEKERNEL_CLAUDE_SETTINGS='${src}' CEKERNEL_FALLBACK_MODEL=haiku; source '${BARE_SCRIPT}'; bare_mode_prepare /ctx; bare_mode_add_env '${out}' FOO=1; printf '%s\n' \"\${CEKERNEL_BARE_FLAGS[@]}\""
  assert_eq "exit status" "0" "$status"
  assert_eq "single --settings is the merged file" "$out" "$(settings_values)"
  assert_eq "--fallback-model value kept" "haiku" \
    "$(printf '%s\n' "$output" | awk 'prev == "--fallback-model" {print} {prev = $0}')"
}

@test "bare_mode_add_env rejects an empty key" {
  run_add_env "" "${BATS_TEST_TMPDIR}/merged.json" =VALUE
  assert_eq "exit status" "1" "$status"
}

@test "bare_mode_add_env leaves no output file when the merge fails" {
  local src="${BATS_TEST_TMPDIR}/user.json" out="${BATS_TEST_TMPDIR}/merged.json"
  printf '%s\n' '{"env":"not-an-object"}' > "$src"
  run_add_env "$src" "$out" FOO=1
  assert_eq "exit status" "1" "$status"
  assert_not_exists "no partial output file" "$out"
}
