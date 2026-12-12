#!/usr/bin/env bats
# check.bats — bats-core tests for spec/tla/check.sh (ADR-0022)
#
# `java` is a PATH shim (ADR-0017): it plays TLC by looking up the
# exit code and output staged for the config named after -config.
# The tests verify the runner's comparison logic, not TLC.

load '../helpers/assertions'
load '../helpers/mock-bin'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  CHECK="${CEKERNEL_DIR}/spec/tla/check.sh"

  SPEC="${BATS_TEST_TMPDIR}/spec"
  TLC_STAGE="${BATS_TEST_TMPDIR}/tlc"
  mkdir -p "$SPEC" "$TLC_STAGE"
  JAR="${BATS_TEST_TMPDIR}/tla2tools.jar"
  touch "$JAR"
  export TLC_STAGE

  mock_bin java '
echo "$*" >> "${TLC_STAGE}/argv.log"
pwd > "${TLC_STAGE}/cwd.log"
cfg=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -config) cfg="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -f "${TLC_STAGE}/${cfg}.out" ]] && cat "${TLC_STAGE}/${cfg}.out"
exit "$(cat "${TLC_STAGE}/${cfg}.rc" 2>/dev/null || echo 0)"
'
}

# stage_tlc <config> <exit-code> [output]
stage_tlc() {
  echo "$2" > "${TLC_STAGE}/$1.rc"
  printf '%s\n' "${3:-}" > "${TLC_STAGE}/$1.out"
}

# manifest <line>... — write the manifest and create every config it names,
# so the manifest and the configs on disk agree unless a test says otherwise.
manifest() {
  printf '%s\n' "$@" > "${SPEC}/manifest.txt"
  local line
  for line in "$@"; do
    set -f
    # shellcheck disable=SC2086
    set -- $line
    set +f
    case "${1:-}" in
      holds|witness) [[ -n "${3:-}" ]] && touch "${SPEC}/$3" ;;
    esac
  done
}

run_check() {
  run bash "$CHECK" --jar "$JAR" "${SPEC}/manifest.txt"
}

@test "holds config that passes: reports ok and exits 0" {
  manifest "holds IssueLockFixed IssueLockFixed.cfg 0 -"
  stage_tlc IssueLockFixed.cfg 0 "Model checking completed. No error has been found."
  run_check
  assert_eq "exit 0" "0" "$status"
  assert_match "ok line" "^ok IssueLockFixed.cfg" "$output"
}

@test "holds config that violates a property: reports FAIL and exits 1" {
  manifest "holds IssueLockFixed IssueLockFixed.cfg 0 -"
  stage_tlc IssueLockFixed.cfg 12 "Error: Invariant MutualExclusion is violated."
  run_check
  assert_eq "exit 1" "1" "$status"
  assert_match "FAIL line" "FAIL IssueLockFixed.cfg: expected exit 0, got 12" "$output"
}

@test "witness that violates the named invariant: reports ok" {
  manifest "witness IssueLock IssueLock.cfg 12 MutualExclusion"
  stage_tlc IssueLock.cfg 12 "Error: Invariant MutualExclusion is violated."
  run_check
  assert_eq "exit 0" "0" "$status"
  assert_match "ok line" "^ok IssueLock.cfg" "$output"
}

@test "witness that violates a different invariant: reports FAIL" {
  manifest "witness IssueLock IssueLock.cfg 12 MutualExclusion"
  stage_tlc IssueLock.cfg 12 "Error: Invariant TypeOK is violated."
  run_check
  assert_eq "exit 1" "1" "$status"
  assert_match "FAIL names the missing violation" "FAIL IssueLock.cfg: .*MutualExclusion" "$output"
}

@test "witness that no longer violates (vacuous): reports FAIL" {
  manifest "witness IssueLock IssueLock.cfg 12 MutualExclusion"
  stage_tlc IssueLock.cfg 0 "Model checking completed. No error has been found."
  run_check
  assert_eq "exit 1" "1" "$status"
  assert_match "FAIL line" "FAIL IssueLock.cfg: expected exit 12, got 0" "$output"
}

@test "witness for an action property is matched by name" {
  manifest "witness WorkerLifecycle WL_TerminatedIsFinal.cfg 13 TerminatedIsFinal"
  stage_tlc WL_TerminatedIsFinal.cfg 13 "Error: Action property TerminatedIsFinal is violated."
  run_check
  assert_eq "exit 0" "0" "$status"

  stage_tlc WL_TerminatedIsFinal.cfg 13 "Error: Action property ResultPreserved is violated."
  run_check
  assert_eq "wrong action property fails" "1" "$status"
}

@test "witness for a liveness property (-) is matched by exit code only" {
  manifest "witness Preemption P_SER.cfg 13 -"
  stage_tlc P_SER.cfg 13 "Error: Temporal properties were violated."
  run_check
  assert_eq "exit 0" "0" "$status"
  assert_match "ok line" "^ok P_SER.cfg" "$output"
}

@test "unguarded entries are reported but do not fail the run" {
  manifest "holds IssueLockFixed IssueLockFixed.cfg 0 -" \
           "unguarded IssueLockFixed LockNamesOwner"
  stage_tlc IssueLockFixed.cfg 0
  run_check
  assert_eq "exit 0" "0" "$status"
  assert_match "unguarded line" "unguarded IssueLockFixed LockNamesOwner" "$output"
}

@test "every config is checked even after a failure" {
  manifest "holds A A.cfg 0 -" "holds B B.cfg 0 -"
  stage_tlc A.cfg 12 "Error: Invariant X is violated."
  stage_tlc B.cfg 0
  run_check
  assert_eq "exit 1" "1" "$status"
  assert_match "A failed" "FAIL A.cfg" "$output"
  assert_match "B still checked" "ok B.cfg" "$output"
}

@test "comments and blank lines are ignored" {
  manifest "# kind module config exit property" "" "holds A A.cfg 0 -"
  stage_tlc A.cfg 0
  run_check
  assert_eq "exit 0" "0" "$status"
}

@test "TLC runs from the manifest directory with -workers 1, the config and the module" {
  manifest "holds IssueLockFixed IssueLockFixed.cfg 0 -"
  stage_tlc IssueLockFixed.cfg 0
  run_check
  assert_eq "exit 0" "0" "$status"
  local argv
  argv="$(cat "${TLC_STAGE}/argv.log")"
  assert_match "uses the jar" "-cp ${JAR} tlc2.TLC" "$argv"
  assert_match "single worker" "-workers 1 " "$argv"
  assert_match "config then module" "-config IssueLockFixed.cfg IssueLockFixed$" "$argv"
  assert_eq "runs in the manifest directory" "$(cd "$SPEC" && pwd)" "$(cat "${TLC_STAGE}/cwd.log")"
}

@test "malformed manifest lines exit 2" {
  local line
  for line in "bogus A A.cfg 0 -" \
              "holds A A.cfg 12 -" \
              "witness A A.cfg 0 X" \
              "witness A A.cfg 12" \
              "holds A A.cfg 0 - extra" \
              "unguarded A"; do
    manifest "$line"
    run_check
    assert_eq "exit 2 for: ${line}" "2" "$status"
  done
}

@test "a witness expecting exit 12 must name the invariant" {
  manifest "witness IssueLock IssueLock.cfg 12 -"
  run_check
  assert_eq "exit 2" "2" "$status"
}

@test "a manifest with no checks exits 2" {
  manifest "# nothing here" "unguarded A X"
  run_check
  assert_eq "exit 2" "2" "$status"
}

@test "missing --jar or a missing jar file exits 2" {
  manifest "holds A A.cfg 0 -"
  run bash "$CHECK" "${SPEC}/manifest.txt"
  assert_eq "no --jar" "2" "$status"
  run bash "$CHECK" --jar "${BATS_TEST_TMPDIR}/nope.jar" "${SPEC}/manifest.txt"
  assert_eq "jar not found" "2" "$status"
}

@test "a config on disk that the manifest does not list exits 2 before running TLC" {
  manifest "holds A A.cfg 0 -"
  touch "${SPEC}/Forgotten.cfg"
  stage_tlc A.cfg 0
  run_check
  assert_eq "exit 2" "2" "$status"
  assert_match "names the config" "Forgotten.cfg" "$output"
  assert_not_exists "TLC not run" "${TLC_STAGE}/argv.log"
}

@test "a manifest entry whose config file does not exist exits 2" {
  manifest "holds A A.cfg 0 -"
  rm -f "${SPEC}/A.cfg"
  run_check
  assert_eq "exit 2" "2" "$status"
  assert_match "names the config" "A.cfg" "$output"
}

@test "glob characters in a manifest line are not expanded" {
  manifest "holds * A.cfg 0 -"
  touch "${SPEC}/x" "${SPEC}/y"
  stage_tlc A.cfg 0
  run bash -c "cd '${SPEC}' && bash '${CHECK}' --jar '${JAR}' manifest.txt"
  assert_eq "exit 0" "0" "$status"
  assert_match "module passed literally" "-config A.cfg \\*$" "$(cat "${TLC_STAGE}/argv.log")"
}
