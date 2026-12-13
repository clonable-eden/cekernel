#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# check-adr-numbers.bats — bats-core tests for scripts/ci/check-adr-numbers.sh
# (ADR-0024): duplicate ADR numbers fail noisily; a clean directory is silent.

load '../helpers/assertions'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  CHECK="${CEKERNEL_DIR}/scripts/ci/check-adr-numbers.sh"
  ADR="${BATS_TEST_TMPDIR}/adr"
  mkdir -p "$ADR"
}

adr() { touch "${ADR}/$1"; }

@test "unique numbers: exit 0 and no output" {
  adr 0001-first.md
  adr 0002-second.md
  adr 0010-tenth.md
  run "$CHECK" "$ADR"
  assert_eq "exit code" "0" "$status"
  assert_eq "stdout" "" "$output"
}

@test "two ADRs share a number: exit 1, naming the number and both files" {
  adr 0017-other.md
  adr 0018-stop-hook.md
  adr 0018-platform-contracts.md
  run --separate-stderr "$CHECK" "$ADR"
  assert_eq "exit code" "1" "$status"
  assert_eq "stdout" "" "$output"
  assert_match "stderr names 0018" "0018" "$stderr"
  assert_match "stderr names 0018-stop-hook.md" "0018-stop-hook.md" "$stderr"
  assert_match "stderr names 0018-platform-contracts.md" "0018-platform-contracts.md" "$stderr"
  assert_not_match "unique ADR not reported" "0017-other.md" "$stderr"
}

@test "three ADRs share a number: all three are reported" {
  adr 0024-a.md
  adr 0024-b.md
  adr 0024-c.md
  run --separate-stderr "$CHECK" "$ADR"
  assert_eq "exit code" "1" "$status"
  assert_match "stderr names 0024-a.md" "0024-a.md" "$stderr"
  assert_match "stderr names 0024-b.md" "0024-b.md" "$stderr"
  assert_match "stderr names 0024-c.md" "0024-c.md" "$stderr"
}

@test "two different numbers duplicated: both are reported" {
  adr 0003-a.md
  adr 0003-b.md
  adr 0005-a.md
  adr 0005-b.md
  run --separate-stderr "$CHECK" "$ADR"
  assert_eq "exit code" "1" "$status"
  assert_match "stderr names 0003-b.md" "0003-b.md" "$stderr"
  assert_match "stderr names 0005-b.md" "0005-b.md" "$stderr"
}

@test "empty directory: exit 0 and no output" {
  run "$CHECK" "$ADR"
  assert_eq "exit code" "0" "$status"
  assert_eq "stdout" "" "$output"
}

@test "files not named NNNN-*.md are ignored" {
  adr 0001-first.md
  adr README.md
  adr 0001-draft.txt
  adr 001-short.md
  adr 0001.md
  mkdir "${ADR}/0001-dir.md"
  run "$CHECK" "$ADR"
  assert_eq "exit code" "0" "$status"
  assert_eq "stdout" "" "$output"
}

@test "missing directory: exit 2 with a usage error" {
  run --separate-stderr "$CHECK" "${BATS_TEST_TMPDIR}/no-such-dir"
  assert_eq "exit code" "2" "$status"
  assert_match "stderr names not a directory" "not a directory" "$stderr"
}

# Default path: the script resolves ../../docs/adr from its own location.
# Run a copy inside a scratch repo layout so the test does not depend on
# the real docs/adr (a real duplicate must surface through the CI check
# step, not as an opaque failure here).
fake_repo_check() {
  FAKE="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${FAKE}/scripts/ci" "${FAKE}/docs/adr"
  cp "$CHECK" "${FAKE}/scripts/ci/"
}

@test "no argument: checks docs/adr next to the script (clean)" {
  fake_repo_check
  touch "${FAKE}/docs/adr/0001-a.md" "${FAKE}/docs/adr/0002-b.md"
  cd "$BATS_TEST_TMPDIR"
  run "${FAKE}/scripts/ci/check-adr-numbers.sh"
  assert_eq "exit code" "0" "$status"
  assert_eq "stdout" "" "$output"
}

@test "no argument: checks docs/adr next to the script (duplicate)" {
  fake_repo_check
  touch "${FAKE}/docs/adr/0007-a.md" "${FAKE}/docs/adr/0007-b.md"
  cd "$BATS_TEST_TMPDIR"
  run --separate-stderr "${FAKE}/scripts/ci/check-adr-numbers.sh"
  assert_eq "exit code" "1" "$status"
  assert_match "stderr names 0007-a.md" "0007-a.md" "$stderr"
  assert_match "stderr names 0007-b.md" "0007-b.md" "$stderr"
}
