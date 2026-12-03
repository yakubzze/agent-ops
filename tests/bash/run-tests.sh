#!/usr/bin/env bash

# Self-contained regression tests for the Bash memory tools. No test framework
# is required; run from any directory with: bash tests/bash/run-tests.sh

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(CDPATH='' cd -P -- "$SCRIPT_DIR/../.." && pwd -P)
LINKER=$REPO_ROOT/scripts/link-memory.sh
DOCTOR=$REPO_ROOT/scripts/memory-doctor.sh
SESSIONS=$REPO_ROOT/scripts/claude-sessions.sh

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-ops-bash-tests.XXXXXX") || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT HUP INT TERM

FAKE_BIN=$TEST_ROOT/fake-bin
mkdir -p "$FAKE_BIN"
printf '#!/usr/bin/env sh\nprintf "Linux\\n"\n' >"$FAKE_BIN/uname"
chmod +x "$FAKE_BIN/uname"

PASSED=0
FAILED=0
SKIPPED=0
CASE_NUMBER=0
STATUS=0
OUTPUT=""
# A test that returns 77 may say why here; run_test resets it per test.
SKIP_REASON=""

linker() {
  PATH="$FAKE_BIN:$PATH" "$LINKER" "$@"
}

doctor() {
  "$DOCTOR" "$@"
}

run_cmd() {
  set +e
  OUTPUT=$("$@" 2>&1)
  STATUS=$?
  set -e
  return 0
}

# Hook mode depends on the report being on stdout: Claude Code drops a hook's
# stderr on exit 0. This keeps the two apart; stderr lands in ERR_OUTPUT.
ERR_OUTPUT=""
run_cmd_split() {
  local err_file=$TEST_ROOT/stderr-capture
  set +e
  OUTPUT=$("$@" 2>"$err_file")
  STATUS=$?
  set -e
  ERR_OUTPUT=$(command cat "$err_file")
  rm -f "$err_file"
  return 0
}

assert_no_stderr() {
  if [ -n "$ERR_OUTPUT" ]; then
    printf '    expected nothing on stderr, got:\n%s\n' "$ERR_OUTPUT" >&2
    return 1
  fi
}

new_case() {
  CASE_NUMBER=$((CASE_NUMBER + 1))
  CASE_DIR=$TEST_ROOT/case-$CASE_NUMBER
  mkdir -p "$CASE_DIR"
}

assert_status() {
  if [ "$STATUS" -ne "$1" ]; then
    printf '    expected status %s, got %s\n%s\n' "$1" "$STATUS" "$OUTPUT" >&2
    return 1
  fi
}

assert_contains() {
  case "$OUTPUT" in
    *"$1"*) return 0 ;;
    *) printf '    output did not contain: %s\n%s\n' "$1" "$OUTPUT" >&2; return 1 ;;
  esac
}

assert_not_contains() {
  case "$OUTPUT" in
    *"$1"*) printf '    output unexpectedly contained: %s\n%s\n' "$1" "$OUTPUT" >&2; return 1 ;;
    *) return 0 ;;
  esac
}

assert_real_dir() {
  # shellcheck disable=SC2015  # Both tests are pure; the block only runs when the first fails.
  [ -d "$1" ] && [ ! -L "$1" ] || {
    printf '    expected a real directory: %s\n' "$1" >&2
    return 1
  }
}

test_argument_errors_are_exit_2() {
  run_cmd linker --project
  assert_status 2 || return 1
  assert_contains 'requires a non-empty value' || return 1
  run_cmd doctor --projects-dir
  assert_status 2 || return 1
  run_cmd linker --project p --store /tmp extra
  assert_status 2 || return 1
}

test_relative_dry_run_is_read_only() {
  new_case
  mkdir -p "$CASE_DIR/projects/my project/memory"
  printf 'opaque\n' >"$CASE_DIR/projects/my project/memory/data.bin"
  (
    cd "$CASE_DIR" || exit 1
    run_cmd linker --projects-dir ./projects --project 'my project' --store './stable store' --name 'Pamięć' --dry-run
    assert_status 0 && assert_contains 'Dry run complete.' && [ ! -e "$CASE_DIR/stable store" ]
  ) || return 1
  assert_real_dir "$CASE_DIR/projects/my project/memory" || return 1
}

test_every_entry_causes_conflict_refusal() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store/p/empty-directory"
  printf 'source\n' >"$CASE_DIR/projects/p/memory/no-extension"
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'both sides contain directory entries' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -d "$CASE_DIR/store/p/empty-directory" ] || return 1
}

test_destination_file_is_never_overwritten() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store"
  printf 'source\n' >"$CASE_DIR/projects/p/memory/source.txt"
  printf 'keep me\n' >"$CASE_DIR/store/p"
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'destination exists but is not a directory' || return 1
  [ "$(command cat "$CASE_DIR/store/p")" = 'keep me' ] || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
}

test_traversal_and_nesting_are_rejected() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store"
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store/../escape" --dry-run
  assert_status 2 || return 1
  assert_contains 'parent traversal' || return 1
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project ../p --store "$CASE_DIR/store" --dry-run
  assert_status 2 || return 1
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/projects/p" --name memory --dry-run
  assert_status 1 || return 1
  assert_contains 'same path' || return 1
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/projects/p/memory" --name child --dry-run
  assert_status 1 || return 1
  assert_contains 'contain one another' || return 1
}

test_ln_failure_rolls_back_source_and_destination() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store" "$CASE_DIR/fail-bin"
  printf 'important\n' >"$CASE_DIR/projects/p/memory/.hidden-state"
  printf '#!/usr/bin/env sh\nexit 77\n' >"$CASE_DIR/fail-bin/ln"
  chmod +x "$CASE_DIR/fail-bin/ln"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  failing_linker() {
    PATH="$CASE_DIR/fail-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }
  run_cmd failing_linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'Rollback complete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/.hidden-state" ] || return 1
  [ ! -e "$CASE_DIR/store/p" ] && [ ! -L "$CASE_DIR/store/p" ] || return 1
  shopt -s nullglob
  local backups=("$CASE_DIR/projects/p/memory.backup-"*)
  local stages=("$CASE_DIR/store/.agent-ops-"*)
  shopt -u nullglob
  [ "${#backups[@]}" -eq 0 ] && [ "${#stages[@]}" -eq 0 ] || return 1
}

test_empty_destination_hold_restores_exact_shape() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store/p" "$CASE_DIR/fail-bin"
  printf 'important\n' >"$CASE_DIR/projects/p/memory/state.bin"
  printf '#!/usr/bin/env sh\nexit 77\n' >"$CASE_DIR/fail-bin/ln"
  chmod +x "$CASE_DIR/fail-bin/ln"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  failing_linker_with_empty_dest() {
    PATH="$CASE_DIR/fail-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }

  run_cmd failing_linker_with_empty_dest --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'Rollback complete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
  assert_real_dir "$CASE_DIR/store/p" || return 1
  [ -z "$(find "$CASE_DIR/store/p" -mindepth 1 -print -quit)" ] || return 1
  shopt -s nullglob
  local artifacts=("$CASE_DIR/store/.agent-ops-"*)
  shopt -u nullglob
  [ "${#artifacts[@]}" -eq 0 ] || return 1
}

test_interrupted_mv_rolls_back_after_the_rename() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store" "$CASE_DIR/interrupt-bin"
  printf 'must survive\n' >"$CASE_DIR/projects/p/memory/state.bin"
  local real_mv
  real_mv=$(command -v mv) || return 1
  cat >"$CASE_DIR/interrupt-bin/mv" <<'EOF'
#!/usr/bin/env sh
"$AGENT_OPS_REAL_MV" "$@" || exit $?
case "$1:$2" in
  */memory:*.backup-*/memory) kill -TERM "$PPID" ;;
esac
exit 0
EOF
  chmod +x "$CASE_DIR/interrupt-bin/mv"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  interrupting_linker() {
    AGENT_OPS_REAL_MV=$real_mv PATH="$CASE_DIR/interrupt-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }
  run_cmd interrupting_linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  [ "$STATUS" -eq 143 ] || {
    printf '    expected signal status 143, got %s\n%s\n' "$STATUS" "$OUTPUT" >&2
    return 1
  }
  assert_contains 'Rollback complete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
  [ ! -e "$CASE_DIR/store/p" ] && [ ! -L "$CASE_DIR/store/p" ] || return 1
}

test_source_change_before_backup_is_preserved_and_refused() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store" "$CASE_DIR/change-bin"
  printf 'initial\n' >"$CASE_DIR/projects/p/memory/state.bin"
  local real_mv
  real_mv=$(command -v mv) || return 1
  cat >"$CASE_DIR/change-bin/mv" <<'EOF'
#!/usr/bin/env sh
case "$1" in
  */memory) printf 'late write\n' >"$1/late-write.bin" ;;
esac
exec "$AGENT_OPS_REAL_MV" "$@"
EOF
  chmod +x "$CASE_DIR/change-bin/mv"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  changing_linker() {
    AGENT_OPS_REAL_MV=$real_mv PATH="$CASE_DIR/change-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }
  run_cmd changing_linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'source changed between copy verification and backup' || return 1
  assert_contains 'Rollback complete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
  [ -f "$CASE_DIR/projects/p/memory/late-write.bin" ] || return 1
  [ ! -e "$CASE_DIR/store/p" ] && [ ! -L "$CASE_DIR/store/p" ] || return 1
}

test_doctor_counts_arbitrary_content() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory/empty-only"
  run_cmd doctor --projects-dir "$CASE_DIR/projects"
  assert_status 1 || return 1
  assert_contains 'AT RISK' || return 1
  assert_contains '1 item(s)' || return 1
  assert_contains 'legacy/default-layout scan' || return 1
  assert_contains '/memory (or /context)' || return 1
}

test_doctor_relative_empty_layout() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory"
  (
    cd "$CASE_DIR" || exit 1
    run_cmd doctor --projects-dir ./projects
    assert_status 0 && assert_contains 'empty legacy/default directory'
  )
}

test_linker_rejects_unreadable_regular_file() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store"
  printf 'secret bytes\n' >"$CASE_DIR/projects/p/memory/unreadable.bin"
  chmod 000 "$CASE_DIR/projects/p/memory/unreadable.bin" || return 77
  if command cat "$CASE_DIR/projects/p/memory/unreadable.bin" >/dev/null 2>&1; then
    chmod 600 "$CASE_DIR/projects/p/memory/unreadable.bin" || true
    return 77
  fi
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store" --dry-run
  chmod 600 "$CASE_DIR/projects/p/memory/unreadable.bin" || true
  assert_status 1 || return 1
  assert_contains 'cannot inspect all source content' || return 1
}

test_linker_rejects_uninspectable_project_directory() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store"
  printf 'state\n' >"$CASE_DIR/projects/p/memory/state.bin"
  chmod 000 "$CASE_DIR/projects/p" || return 77
  if command ls -A "$CASE_DIR/projects/p" >/dev/null 2>&1; then
    chmod 700 "$CASE_DIR/projects/p" || true
    return 77
  fi
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store" --dry-run
  chmod 700 "$CASE_DIR/projects/p" || true
  assert_status 2 || return 1
  assert_contains 'project directory cannot be inspected' || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
}

test_doctor_rejects_uninspectable_projects_root() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory"
  chmod 000 "$CASE_DIR/projects" || return 77
  if command ls -A "$CASE_DIR/projects" >/dev/null 2>&1; then
    chmod 700 "$CASE_DIR/projects" || true
    return 77
  fi
  run_cmd doctor --projects-dir "$CASE_DIR/projects"
  chmod 700 "$CASE_DIR/projects" || true
  assert_status 2 || return 1
  assert_contains 'no readable legacy/default projects directory' || return 1
}

test_linker_rejects_nested_symbolic_links() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/projects/p/shared" "$CASE_DIR/store"
  printf 'must remain here\n' >"$CASE_DIR/projects/p/shared/state.txt"
  ln -s ../shared "$CASE_DIR/projects/p/memory/topic-link" || return 1

  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'nested symbolic links are not migrated automatically' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -L "$CASE_DIR/projects/p/memory/topic-link" ] || return 1
  [ -f "$CASE_DIR/projects/p/memory/topic-link/state.txt" ] || return 1
  [ ! -e "$CASE_DIR/store/p" ] && [ ! -L "$CASE_DIR/store/p" ] || return 1
}

# Probe actual symlink semantics. Git Bash commonly copies directories for
# `ln -s`; link-dependent tests are skipped there while dry-run/refusal and
# rollback tests still run.
NATIVE_LINKS=0
mkdir -p "$TEST_ROOT/link-probe-target"
if ln -s "$TEST_ROOT/link-probe-target" "$TEST_ROOT/link-probe" 2>/dev/null && [ -L "$TEST_ROOT/link-probe" ]; then
  NATIVE_LINKS=1
fi
rm -rf "$TEST_ROOT/link-probe" "$TEST_ROOT/link-probe-target"

test_success_spaces_unicode_and_idempotency() {
  new_case
  mkdir -p "$CASE_DIR/projects/projekt ą/memory/empty-dir" "$CASE_DIR/store with space/pamięć Ω"
  printf 'binary-ish\n' >"$CASE_DIR/projects/projekt ą/memory/.hidden"
  printf 'anything\n' >"$CASE_DIR/projects/projekt ą/memory/state.dat"
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project 'projekt ą' --store "$CASE_DIR/store with space" --name 'pamięć Ω'
  assert_status 0 || return 1
  [ -L "$CASE_DIR/projects/projekt ą/memory" ] || return 1
  [ -f "$CASE_DIR/store with space/pamięć Ω/.hidden" ] || return 1
  [ -d "$CASE_DIR/store with space/pamięć Ω/empty-dir" ] || return 1
  shopt -s nullglob
  local backups=("$CASE_DIR/projects/projekt ą/memory.backup-"*)
  shopt -u nullglob
  [ "${#backups[@]}" -eq 1 ] || return 1
  [ -f "${backups[0]}/memory/state.dat" ] || return 1
  run_cmd linker --projects-dir "$CASE_DIR/projects" --project 'projekt ą' --store "$CASE_DIR/store with space" --name 'pamięć Ω'
  assert_status 0 || return 1
  assert_contains 'Already linked' || return 1
}

test_existing_link_rejects_nested_symbolic_links() {
  new_case
  mkdir -p "$CASE_DIR/projects/p" "$CASE_DIR/store/p" "$CASE_DIR/store/shared"
  printf 'must remain here\n' >"$CASE_DIR/store/shared/state.txt"
  ln -s ../shared "$CASE_DIR/store/p/topic-link" || return 1
  ln -s "$CASE_DIR/store/p" "$CASE_DIR/projects/p/memory" || return 1

  run_cmd linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'nested symbolic links are not accepted automatically' || return 1
  [ -L "$CASE_DIR/projects/p/memory" ] || return 1
  [ -L "$CASE_DIR/store/p/topic-link" ] || return 1
  [ -f "$CASE_DIR/store/p/topic-link/state.txt" ] || return 1
}

test_interrupted_ln_after_creation_rolls_back() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store" "$CASE_DIR/interrupt-bin"
  printf 'must survive too\n' >"$CASE_DIR/projects/p/memory/state.bin"
  local real_ln
  real_ln=$(command -v ln) || return 1
  cat >"$CASE_DIR/interrupt-bin/ln" <<'EOF'
#!/usr/bin/env sh
"$AGENT_OPS_REAL_LN" "$@" || exit $?
kill -TERM "$PPID"
exit 0
EOF
  chmod +x "$CASE_DIR/interrupt-bin/ln"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  interrupting_linker() {
    AGENT_OPS_REAL_LN=$real_ln PATH="$CASE_DIR/interrupt-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }
  run_cmd interrupting_linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  [ "$STATUS" -eq 143 ] || {
    printf '    expected signal status 143, got %s\n%s\n' "$STATUS" "$OUTPUT" >&2
    return 1
  }
  assert_contains 'Rollback complete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
  [ ! -e "$CASE_DIR/store/p" ] && [ ! -L "$CASE_DIR/store/p" ] || return 1
}

test_destination_write_during_failure_is_preserved() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/store" "$CASE_DIR/change-bin"
  printf 'original\n' >"$CASE_DIR/projects/p/memory/state.bin"
  local real_ln
  real_ln=$(command -v ln) || return 1
  cat >"$CASE_DIR/change-bin/ln" <<'EOF'
#!/usr/bin/env sh
"$AGENT_OPS_REAL_LN" "$@" || exit $?
printf 'external write\n' >"$2/external-write.txt"
exit 75
EOF
  chmod +x "$CASE_DIR/change-bin/ln"
  # Passed by name to run_cmd.
  # shellcheck disable=SC2329,SC2317
  changing_linker() {
    AGENT_OPS_REAL_LN=$real_ln PATH="$CASE_DIR/change-bin:$FAKE_BIN:$PATH" "$LINKER" "$@"
  }

  run_cmd changing_linker --projects-dir "$CASE_DIR/projects" --project p --store "$CASE_DIR/store"
  assert_status 1 || return 1
  assert_contains 'destination changed after creation; preserved' || return 1
  assert_contains 'automatic rollback was incomplete' || return 1
  assert_real_dir "$CASE_DIR/projects/p/memory" || return 1
  [ -f "$CASE_DIR/projects/p/memory/state.bin" ] || return 1
  [ -f "$CASE_DIR/store/p/external-write.txt" ] || return 1
  [ -f "$CASE_DIR/store/p/state.bin" ] || return 1
}

test_doctor_verification_orphan_and_invalid() {
  new_case
  mkdir -p "$CASE_DIR/projects/linked" "$CASE_DIR/projects/orphan" "$CASE_DIR/projects/file-target" "$CASE_DIR/store/linked"
  printf 'x\n' >"$CASE_DIR/store/linked/data.weird"
  printf 'not a directory\n' >"$CASE_DIR/target-file"
  ln -s "$CASE_DIR/store/linked" "$CASE_DIR/projects/linked/memory" || return 1
  ln -s "$CASE_DIR/missing" "$CASE_DIR/projects/orphan/memory" || return 1
  ln -s "$CASE_DIR/target-file" "$CASE_DIR/projects/file-target/memory" || return 1

  run_cmd doctor --projects-dir "$CASE_DIR/projects"
  assert_status 1 || return 1
  assert_contains 'LINKED' || return 1
  assert_contains 'stability not verified' || return 1
  assert_contains 'ORPHAN' || return 1
  assert_contains 'INVALID' || return 1

  rm "$CASE_DIR/projects/orphan/memory" "$CASE_DIR/projects/file-target/memory"
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --stable-root "$CASE_DIR/store"
  assert_status 0 || return 1
  assert_contains 'OK' || return 1
}

test_doctor_internal_link_is_always_at_risk() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/internal" "$CASE_DIR/projects/p"
  printf 'x\n' >"$CASE_DIR/projects/p/internal/data"
  ln -s "$CASE_DIR/projects/p/internal" "$CASE_DIR/projects/p/memory" || return 1
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --stable-root "$CASE_DIR/projects"
  assert_status 1 || return 1
  assert_contains 'inside legacy tree' || return 1
  assert_not_contains '  OK' || return 1
}

# The target exists; one file inside it cannot be read. Measured 2026-09-30: an
# iCloud file that failed to hydrate got the whole link called missing, which
# invites recreating a directory that is still there.
test_doctor_labels_unreadable_target_content() {
  new_case
  if [ "$(id -u)" -eq 0 ]; then
    SKIP_REASON='running as root, which reads a mode-000 file anyway'
    return 77
  fi
  # p: one file in the target cannot be read. q: the target directory itself
  # cannot be entered. Both targets exist and are directories.
  mkdir -p "$CASE_DIR/projects/p" "$CASE_DIR/projects/q" "$CASE_DIR/store/p" "$CASE_DIR/store/q"
  printf 'fine\n' >"$CASE_DIR/store/p/readable.md"
  printf 'secret bytes\n' >"$CASE_DIR/store/p/unreadable.bin"
  printf 'fine\n' >"$CASE_DIR/store/q/readable.md"
  ln -s "$CASE_DIR/store/p" "$CASE_DIR/projects/p/memory" || return 1
  ln -s "$CASE_DIR/store/q" "$CASE_DIR/projects/q/memory" || return 1
  chmod 000 "$CASE_DIR/store/p/unreadable.bin" "$CASE_DIR/store/q" || return 77
  if command cat "$CASE_DIR/store/p/unreadable.bin" >/dev/null 2>&1 ||
    (cd "$CASE_DIR/store/q" 2>/dev/null); then
    chmod 600 "$CASE_DIR/store/p/unreadable.bin" || true
    chmod 700 "$CASE_DIR/store/q" || true
    return 77
  fi
  local manual_status manual_output
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --stable-root "$CASE_DIR/store" --project-dir "$CASE_DIR"
  manual_status=$STATUS
  manual_output=$OUTPUT
  run_cmd_split doctor --hook --projects-dir "$CASE_DIR/projects" --stable-root "$CASE_DIR/store" --project-dir "$CASE_DIR"
  chmod 600 "$CASE_DIR/store/p/unreadable.bin" || true
  chmod 700 "$CASE_DIR/store/q" || true
  if ! command cat "$CASE_DIR/store/p/unreadable.bin" >/dev/null 2>&1 ||
    ! command cat "$CASE_DIR/store/q/readable.md" >/dev/null 2>&1; then
    printf '    the test did not restore read access\n' >&2
    return 1
  fi

  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'UNREADABLE' || return 1
  assert_contains 'UNREADABLE: the target exists but some content could not be read' || return 1

  STATUS=$manual_status
  OUTPUT=$manual_output
  assert_status 1 || return 1
  assert_contains 'UNREADABLE' || return 1
  assert_contains 'unreadable.bin' || return 1
  assert_contains 'cannot enter the target directory' || return 1
  assert_contains '0 orphaned, 2 unreadable, 0 invalid.' || return 1
  assert_contains 'It is not missing and must not be recreated' || return 1
  assert_not_contains 'ORPHAN' || return 1
  assert_not_contains 'INVALID' || return 1
  assert_not_contains '  OK' || return 1
}

# Claude Code adds a SessionStart hook's plain-text stdout to the agent's context
# only on exit 0 (Claude Code 2.1.283 hooks reference, read 2026-09-30). A doctor
# that exits 1 there has its diagnosis dropped - which is how dangling links went
# unnoticed for weeks.
test_doctor_hook_is_silent_when_healthy() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory"
  run_cmd_split doctor --hook --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 0 || return 1
  assert_no_stderr || return 1
  [ -z "$OUTPUT" ] || {
    printf '    a healthy hook run must print nothing, got:\n%s\n' "$OUTPUT" >&2
    return 1
  }
}

test_doctor_hook_reports_problems_and_exits_0() {
  new_case
  # A space and an apostrophe force quoting in the printed full-report command.
  local projects="$CASE_DIR/team's projects" quiet_output line full
  mkdir -p "$projects/p/memory"
  printf 'x\n' >"$projects/p/memory/state.md"

  run_cmd doctor --quiet --projects-dir "$projects" --project-dir "$CASE_DIR"
  assert_status 1 || return 1
  quiet_output=$OUTPUT

  run_cmd_split doctor --hook --projects-dir "$projects" --project-dir "$CASE_DIR"
  assert_status 0 || return 1
  assert_no_stderr || return 1
  case $OUTPUT in
    'agent-ops memory doctor: agent memory needs attention.'*) ;;
    *)
      printf '    hook report does not open with the lead line:\n%s\n' "$OUTPUT" >&2
      return 1
      ;;
  esac
  assert_contains 'AT RISK' || return 1
  assert_contains '1 project(s): 0 verified, 0 linked/unverified, 1 at risk, 0 orphaned, 0 unreadable, 0 invalid.' || return 1
  assert_contains 'AT RISK: memory sits in the path-derived layout' || return 1
  assert_contains 'A manual run exits 1. Full report: bash ' || return 1
  assert_not_contains 'legacy/default-layout scan' || return 1
  assert_not_contains '--hook' || return 1
  assert_not_contains "$(printf '\033[')" || return 1

  # The problem lines are exactly what --quiet prints.
  while IFS= read -r line; do
    case $line in
      '  '*) assert_contains "$line" || return 1 ;;
    esac
  done <<EOF
$quiet_output
EOF

  # The printed command reproduces the manual run.
  full=${OUTPUT##*Full report: }
  run_cmd eval "$full"
  assert_status 1 || return 1
  assert_contains 'legacy/default-layout scan' || return 1

  # Without the flag nothing changes: a gate still fails.
  run_cmd doctor --projects-dir "$projects" --project-dir "$CASE_DIR"
  assert_status 1 || return 1
}

test_doctor_hook_reports_argument_errors_and_exits_0() {
  new_case
  run_cmd_split doctor --hook --no-such-option
  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'agent memory needs attention; the audit could not run.' || return 1
  assert_contains 'error: unknown argument: --no-such-option' || return 1
  assert_contains 'A manual run exits 2.' || return 1

  # --hook after the bad argument is still honoured.
  run_cmd_split doctor --no-such-option --hook
  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'error: unknown argument: --no-such-option' || return 1

  run_cmd_split doctor --hook --stable-root
  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'error: --stable-root requires a non-empty value' || return 1
  assert_contains 'A manual run exits 2.' || return 1

  run_cmd_split doctor --hook --projects-dir "$CASE_DIR/missing"
  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'no readable legacy/default projects directory' || return 1
  assert_contains 'A manual run exits 2.' || return 1

  run_cmd doctor --no-such-option
  assert_status 2 || return 1
}

# A failure under `set -e` ends the audit early, and its message goes to stderr,
# which Claude Code drops on exit 0. The report must still say that it stopped.
test_doctor_hook_reports_an_unexpected_failure() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory" "$CASE_DIR/fail-bin"
  printf '#!/usr/bin/env sh\nexit 1\n' >"$CASE_DIR/fail-bin/basename"
  chmod +x "$CASE_DIR/fail-bin/basename"
  # Passed by name to run_cmd_split.
  # shellcheck disable=SC2329,SC2317
  failing_doctor() {
    PATH="$CASE_DIR/fail-bin:$PATH" "$DOCTOR" "$@"
  }
  run_cmd failing_doctor --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 1 || return 1

  run_cmd_split failing_doctor --hook --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 0 || return 1
  case $OUTPUT in
    'agent-ops memory doctor: agent memory needs attention.'*) ;;
    *)
      printf '    hook report does not open with the lead line:\n%s\n' "$OUTPUT" >&2
      return 1
      ;;
  esac
  assert_contains 'error: the audit stopped early (exit 1); the full report shows why.' || return 1
  assert_contains 'A manual run exits 1. Full report: bash ' || return 1
  assert_not_contains 'project(s):' || return 1
}

# The report lands in every session's context, and Claude Code 2.1.283 keeps a
# hook's plain stdout whole only up to 10,000 characters.
test_doctor_hook_caps_the_lines_it_prints() {
  new_case
  local i count=0 line
  for i in 01 02 03 04 05 06 07 08 09 10 11 12 13 14; do
    mkdir -p "$CASE_DIR/projects/p$i/memory"
    printf 'x\n' >"$CASE_DIR/projects/p$i/memory/state.md"
  done
  run_cmd_split doctor --hook --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 0 || return 1
  assert_no_stderr || return 1
  while IFS= read -r line; do
    case $line in
      '  AT RISK '*) count=$((count + 1)) ;;
    esac
  done <<EOF
$OUTPUT
EOF
  [ "$count" -eq 12 ] || {
    printf '    expected 12 problem lines, got %s:\n%s\n' "$count" "$OUTPUT" >&2
    return 1
  }
  assert_contains '... and 2 more line(s); the full report lists every entry.' || return 1
  assert_contains '14 project(s): 0 verified, 0 linked/unverified, 14 at risk' || return 1
  assert_contains 'A manual run exits 1. Full report: bash ' || return 1
}

test_doctor_hook_reports_an_orphan() {
  new_case
  mkdir -p "$CASE_DIR/projects/p"
  ln -s "$CASE_DIR/missing" "$CASE_DIR/projects/p/memory" || return 1
  run_cmd_split doctor --hook --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 0 || return 1
  assert_no_stderr || return 1
  assert_contains 'ORPHAN' || return 1
  assert_contains 'ORPHAN: the link target is missing' || return 1
  assert_contains 'A manual run exits 1.' || return 1
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$CASE_DIR"
  assert_status 1 || return 1
}

run_test() {
  local name=$1 result
  shift
  SKIP_REASON=""
  if "$@"; then
    PASSED=$((PASSED + 1))
    printf 'ok %s - %s\n' "$PASSED" "$name"
  else
    result=$?
    if [ "$result" -eq 77 ]; then
      SKIPPED=$((SKIPPED + 1))
      printf 'ok - %s # SKIP %s\n' "$name" "${SKIP_REASON:-filesystem does not enforce test permissions}"
    else
      FAILED=$((FAILED + 1))
      printf 'not ok - %s\n' "$name" >&2
    fi
  fi
}

make_settings_project() {
  # $1 = declared value, $2 = parent directory name (a sync-client name makes the
  # settings file "synced"), $3 = optional raw JSON payload
  local value=$1 parent=${2:-plain-parent} raw=${3:-}
  local project=$CASE_DIR/$parent/my-app
  mkdir -p "$project/.claude" "$CASE_DIR/projects"
  if [ -n "$raw" ]; then
    printf '%s\n' "$raw" >"$project/.claude/settings.local.json"
  else
    printf '{ "autoMemoryDirectory": "%s" }\n' "$value" >"$project/.claude/settings.local.json"
  fi
  printf '%s\n' "$project"
}

test_doctor_handles_an_empty_projects_directory() {
  new_case
  # A fresh install has nothing to scan. Expanding the empty glob array under
  # `set -u` aborts on Bash 3.2, which macOS still ships, so this reports zero
  # projects rather than crashing.
  mkdir -p "$CASE_DIR/projects"
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --skip-settings-check
  assert_status 0 || return 1
  assert_contains '0 project(s)' || return 1
  assert_not_contains 'unbound variable' || return 1
}

test_linker_rejects_the_filesystem_root_without_crashing() {
  new_case
  mkdir -p "$CASE_DIR/projects/p/memory"
  # Same Bash 3.2 empty-array trap on the linker's path canonicaliser: "/" has
  # no components. The caller must get the normal refusal, not a crash.
  run_cmd linker --project p --projects-dir "$CASE_DIR/projects" --store / --dry-run
  assert_not_contains 'unbound variable' || return 1
}

test_doctor_flags_absolute_declaration_in_synced_settings() {
  new_case
  mkdir -p "$CASE_DIR/store"
  # The failure this check exists for: the settings file travels to the other
  # machine, where an absolute path written on this one cannot resolve.
  project=$(make_settings_project "$CASE_DIR/store" Dropbox)
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 1 || return 1
  assert_contains 'SYNCED settings file' || return 1
  assert_contains 'declared memory directory issue(s)' || return 1
}

test_doctor_allows_absolute_declaration_outside_sync() {
  new_case
  mkdir -p "$CASE_DIR/store"
  project=$(make_settings_project "$CASE_DIR/store")
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 0 || return 1
  assert_contains '  OK' || return 1
}

test_doctor_treats_tilde_declaration_as_portable() {
  new_case
  # ~/ resolves per machine, so it is the one absolute-ish form that survives
  # syncing. It must not be read as relative, nor as the synced-path trap.
  # shellcheck disable=SC2088  # the tilde is the literal value under test
  project=$(make_settings_project '~/agent-memory/my-app' OneDrive)
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_not_contains 'relative value' || return 1
  assert_not_contains 'SYNCED settings file' || return 1
}

test_doctor_flags_relative_declaration() {
  new_case
  project=$(make_settings_project 'notes/memory')
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 1 || return 1
  assert_contains 'relative value' || return 1
}

test_doctor_flags_missing_declared_directory() {
  new_case
  project=$(make_settings_project "$CASE_DIR/never-created")
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 1 || return 1
  assert_contains 'does not exist' || return 1
}

test_doctor_skips_settings_on_request() {
  new_case
  project=$(make_settings_project 'notes/memory')
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project" --skip-settings-check
  assert_status 0 || return 1
  assert_not_contains 'declared memory directory' || return 1
}

test_doctor_reports_unparseable_settings() {
  new_case
  # Names the key and then fails to yield a value: both the jq path and the sed
  # fallback must report it rather than read it as "nothing declared".
  project=$(make_settings_project '' plain-parent '{ "autoMemoryDirectory": }')
  run_cmd doctor --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 1 || return 1
  assert_contains 'INVALID' || return 1
}

test_doctor_settings_check_survives_without_jq() {
  new_case
  mkdir -p "$CASE_DIR/store"
  project=$(make_settings_project "$CASE_DIR/store" Dropbox)
  # Exercise the sed fallback explicitly, so the path used on machines without
  # jq is covered even when CI happens to have it installed.
  run_cmd env AGENT_OPS_FORCE_JSON_FALLBACK=1 "$DOCTOR" \
    --projects-dir "$CASE_DIR/projects" --project-dir "$project"
  assert_status 1 || return 1
  assert_contains 'SYNCED settings file' || return 1
}

# --- claude-sessions -------------------------------------------------------

sessions() {
  "$SESSIONS" "$@"
}

slug_of() {
  printf '%s' "${1//[!A-Za-z0-9]/-}"
}

# Writes a transcript the way Claude Code files one, under the folder named
# after its working directory, and sets TRANSCRIPT. Further arguments are extra
# JSON lines.
make_transcript() {
  local config=$1 cwd=$2 id=$3 folder line
  shift 3
  folder=$config/projects/$(slug_of "$cwd")
  mkdir -p "$folder"
  {
    printf '{"type":"user","cwd":"%s","sessionId":"%s","message":{"role":"user","content":"hi"}}\n' "$cwd" "$id"
    for line in "$@"; do printf '%s\n' "$line"; done
  } >"$folder/$id.jsonl"
  TRANSCRIPT=$folder/$id.jsonl
}

assert_order() {
  case "$OUTPUT" in
    *"$1"*"$2"*) return 0 ;;
    *) printf '    expected %s before %s:\n%s\n' "$1" "$2" "$OUTPUT" >&2; return 1 ;;
  esac
}

test_sessions_list_newest_first_and_resume_in_their_folder() {
  new_case
  local config=$CASE_DIR/config alpha=$CASE_DIR/work/alpha beta=$CASE_DIR/work/beta
  local a=11111111-1111-4111-8111-111111111111 b=22222222-2222-4222-8222-222222222222
  mkdir -p "$alpha" "$beta"
  make_transcript "$config" "$alpha" "$a" \
    '{"type":"ai-title","aiTitle":"Generated alpha","sessionId":"x"}' \
    '{"type":"custom-title","customTitle":"Named alpha","sessionId":"x"}'
  touch -t 202601010000 "$TRANSCRIPT"
  make_transcript "$config" "$beta" "$b" '{"type":"ai-title","aiTitle":"Beta work","sessionId":"x"}'
  # Neither a subagent transcript nor a file without a session id is a session.
  mkdir -p "${TRANSCRIPT%.jsonl}/subagents"
  printf '{"type":"ai-title","aiTitle":"Subagent"}\n{"type":"user","cwd":"%s"}\n' "$beta" \
    >"${TRANSCRIPT%.jsonl}/subagents/agent-1.jsonl"
  printf '{"type":"ai-title","aiTitle":"Stray"}\n{"type":"user","cwd":"%s"}\n' "$beta" \
    >"${TRANSCRIPT%/*}/notes.jsonl"

  run_cmd sessions --config-dir "$config" --list
  assert_status 0 || return 1
  assert_order 'Beta work' 'Named alpha' || return 1
  assert_not_contains 'Generated alpha' || return 1
  assert_not_contains 'Subagent' || return 1
  assert_not_contains 'Stray' || return 1

  run_cmd sessions --config-dir "$config" --pick 2 --dry-run
  assert_status 0 || return 1
  assert_contains "cd $alpha" || return 1
  assert_contains "claude --resume $a" || return 1
}

test_sessions_belong_to_the_folder_that_holds_them() {
  new_case
  local config=$CASE_DIR/config alpha=$CASE_DIR/work/alpha other=$CASE_DIR/work/other moved=$CASE_DIR/work/moved
  local a=33333333-3333-4333-8333-333333333333 b=44444444-4444-4444-8444-444444444444
  mkdir -p "$alpha" "$other" "$moved"
  # A later working directory elsewhere, such as a tool's shell, does not move it.
  make_transcript "$config" "$alpha" "$a" \
    '{"type":"ai-title","aiTitle":"Stays home","sessionId":"x"}' \
    "{\"type\":\"attachment\",\"cwd\":\"$other\"}"
  # A relocated session belongs to the folder it moved to.
  make_transcript "$config" "$alpha" "$b" \
    '{"type":"ai-title","aiTitle":"Moved away","sessionId":"x"}' \
    "{\"type\":\"relocated\",\"sessionId\":\"$b\",\"relocatedCwd\":\"$moved\"}"
  mkdir -p "$config/projects/$(slug_of "$moved")"
  mv "$TRANSCRIPT" "$config/projects/$(slug_of "$moved")/"

  run_cmd sessions --config-dir "$config" 'stays home' --pick 1 --dry-run
  assert_status 0 || return 1
  assert_contains "cd $alpha" || return 1
  run_cmd sessions --config-dir "$config" 'moved away' --pick 1 --dry-run
  assert_status 0 || return 1
  assert_contains "cd $moved" || return 1
}

test_sessions_search_ignores_case_and_accents() {
  new_case
  local config=$CASE_DIR/config work=$CASE_DIR/work
  mkdir -p "$work"
  make_transcript "$config" "$work" 55555555-5555-4555-8555-555555555555 \
    '{"type":"ai-title","aiTitle":"Żółw w ogrodzie","sessionId":"x"}'
  make_transcript "$config" "$work" 66666666-6666-4666-8666-666666666666 \
    '{"type":"ai-title","aiTitle":"Something else","sessionId":"x"}'

  run_cmd sessions --config-dir "$config" ZOLW --list
  assert_status 0 || return 1
  assert_contains 'Żółw w ogrodzie' || return 1
  assert_not_contains 'Something else' || return 1
  run_cmd sessions --config-dir "$config" nothing-like-this --list
  assert_status 0 || return 1
  assert_contains 'No sessions match' || return 1
  run_cmd sessions --config-dir "$config" nothing-like-this --pick 1
  assert_status 1 || return 1
}

test_sessions_read_the_latest_title_of_a_large_transcript() {
  new_case
  local config=$CASE_DIR/config work=$CASE_DIR/work filler i=0
  mkdir -p "$work"
  make_transcript "$config" "$work" 77777777-7777-4777-8777-777777777777 \
    '{"type":"ai-title","aiTitle":"Old title","sessionId":"x"}'
  filler=$(printf '%01000d' 0)
  {
    while [ "$i" -lt 400 ]; do
      printf '{"type":"progress","data":"%s"}\n' "$filler"
      i=$((i + 1))
    done
    printf '%s\n' '{"type":"ai-title","aiTitle":"New title","sessionId":"x"}'
  } >>"$TRANSCRIPT"

  run_cmd sessions --config-dir "$config" --list
  assert_status 0 || return 1
  assert_contains 'New title' || return 1
  assert_not_contains 'Old title' || return 1
}

test_sessions_refuse_one_open_elsewhere_or_without_its_folder() {
  new_case
  local config=$CASE_DIR/config alpha=$CASE_DIR/work/alpha gone=$CASE_DIR/work/gone
  local a=88888888-8888-4888-8888-888888888888 b=99999999-9999-4999-8999-999999999999
  mkdir -p "$alpha" "$config/sessions"
  make_transcript "$config" "$alpha" "$a" '{"type":"ai-title","aiTitle":"Open one","sessionId":"x"}'
  make_transcript "$config" "$gone" "$b" '{"type":"ai-title","aiTitle":"Gone one","sessionId":"x"}'
  touch -t 202601010000 "$TRANSCRIPT"
  # This test's own shell stands in for a running Claude Code process.
  printf '{"pid":%s,"sessionId":"%s","cwd":"%s"}\n' "$$" "$a" "$alpha" >"$config/sessions/$$.json"

  run_cmd sessions --config-dir "$config" --list
  assert_status 0 || return 1
  assert_contains '● Open one' || return 1
  assert_contains 'open in another window' || return 1
  assert_contains '× Gone one' || return 1
  assert_contains 'folder no longer exists' || return 1

  run_cmd sessions --config-dir "$config" --pick 1 --dry-run
  assert_status 1 || return 1
  assert_contains 'open in another window (process' || return 1
  run_cmd sessions --config-dir "$config" --pick 2 --dry-run
  assert_status 1 || return 1
  assert_contains 'no longer exists' || return 1
}

test_sessions_invalid_input_is_exit_2() {
  new_case
  mkdir -p "$CASE_DIR/config/projects"
  run_cmd sessions --config-dir "$CASE_DIR/config" --bogus
  assert_status 2 || return 1
  run_cmd sessions --config-dir "$CASE_DIR/config" --count 0
  assert_status 2 || return 1
  run_cmd sessions --config-dir "$CASE_DIR/config" --list --pick 1
  assert_status 2 || return 1
  run_cmd sessions --config-dir "$CASE_DIR/missing" --list
  assert_status 2 || return 1
  run_cmd sessions --config-dir "$CASE_DIR/config" --list
  assert_status 0 || return 1
  assert_contains 'No Claude Code sessions' || return 1
}

run_test 'argument errors use exit 2' test_argument_errors_are_exit_2
run_test 'relative dry run is read-only' test_relative_dry_run_is_read_only
run_test 'every destination entry causes refusal' test_every_entry_causes_conflict_refusal
run_test 'destination file is not overwritten' test_destination_file_is_never_overwritten
run_test 'traversal and nesting are rejected' test_traversal_and_nesting_are_rejected
run_test 'ln failure rolls the transaction back' test_ln_failure_rolls_back_source_and_destination
run_test 'empty destination rollback restores the exact directory shape' test_empty_destination_hold_restores_exact_shape
run_test 'interrupted mv rolls back after rename' test_interrupted_mv_rolls_back_after_the_rename
run_test 'source changes before backup are preserved and refused' test_source_change_before_backup_is_preserved_and_refused
run_test 'doctor counts arbitrary content' test_doctor_counts_arbitrary_content
run_test 'doctor supports relative empty layout' test_doctor_relative_empty_layout
run_test 'linker rejects unreadable regular files' test_linker_rejects_unreadable_regular_file
run_test 'linker rejects an uninspectable project directory' test_linker_rejects_uninspectable_project_directory
run_test 'doctor rejects an uninspectable projects root' test_doctor_rejects_uninspectable_projects_root
run_test 'doctor handles an empty projects directory' test_doctor_handles_an_empty_projects_directory
run_test 'linker refuses the filesystem root without crashing' test_linker_rejects_the_filesystem_root_without_crashing
run_test 'doctor flags an absolute declaration in a synced settings file' test_doctor_flags_absolute_declaration_in_synced_settings
run_test 'doctor allows an absolute declaration outside a synced folder' test_doctor_allows_absolute_declaration_outside_sync
run_test 'doctor treats a ~/ declaration as portable' test_doctor_treats_tilde_declaration_as_portable
run_test 'doctor flags a relative declaration as ignored' test_doctor_flags_relative_declaration
run_test 'doctor flags a declared directory that does not exist' test_doctor_flags_missing_declared_directory
run_test 'doctor skips the settings check on request' test_doctor_skips_settings_on_request
run_test 'doctor reports unparseable settings' test_doctor_reports_unparseable_settings
run_test 'doctor settings check works without jq' test_doctor_settings_check_survives_without_jq
run_test 'doctor hook mode is silent and exits 0 when healthy' test_doctor_hook_is_silent_when_healthy
run_test 'doctor hook mode reports problems on stdout and exits 0' test_doctor_hook_reports_problems_and_exits_0
run_test 'doctor hook mode reports argument errors and exits 0' test_doctor_hook_reports_argument_errors_and_exits_0
run_test 'doctor hook mode reports an unexpected failure and exits 0' test_doctor_hook_reports_an_unexpected_failure
run_test 'doctor hook mode caps the problem lines it prints' test_doctor_hook_caps_the_lines_it_prints
run_test 'sessions list newest first and resume in their folder' test_sessions_list_newest_first_and_resume_in_their_folder
run_test 'sessions belong to the folder that holds them' test_sessions_belong_to_the_folder_that_holds_them
run_test 'sessions search ignores case and accents' test_sessions_search_ignores_case_and_accents
run_test 'sessions read the latest title of a large transcript' test_sessions_read_the_latest_title_of_a_large_transcript
run_test 'sessions refuse one open elsewhere or without its folder' test_sessions_refuse_one_open_elsewhere_or_without_its_folder
run_test 'sessions invalid input is exit 2' test_sessions_invalid_input_is_exit_2

if [ "$NATIVE_LINKS" -eq 1 ]; then
  run_test 'nested symbolic links are refused without mutation' test_linker_rejects_nested_symbolic_links
  run_test 'success handles spaces/Unicode and is idempotent' test_success_spaces_unicode_and_idempotency
  run_test 'existing links are rechecked for nested symbolic links' test_existing_link_rejects_nested_symbolic_links
  run_test 'interrupted ln rolls back after link creation' test_interrupted_ln_after_creation_rolls_back
  run_test 'a concurrent destination write is preserved during rollback' test_destination_write_during_failure_is_preserved
  run_test 'doctor distinguishes unverified, orphan, invalid and verified' test_doctor_verification_orphan_and_invalid
  run_test 'doctor rejects links inside the projects tree' test_doctor_internal_link_is_always_at_risk
  run_test 'doctor labels unreadable target content UNREADABLE, never OK' test_doctor_labels_unreadable_target_content
  run_test 'doctor hook mode reports an orphan and exits 0' test_doctor_hook_reports_an_orphan
else
  SKIPPED=$((SKIPPED + 9))
  printf 'ok - nested symbolic-link refusal # SKIP native symlinks unavailable\n'
  printf 'ok - success handles spaces/Unicode and is idempotent # SKIP native symlinks unavailable\n'
  printf 'ok - existing-link nested symbolic-link refusal # SKIP native symlinks unavailable\n'
  printf 'ok - interrupted ln rollback # SKIP native symlinks unavailable\n'
  printf 'ok - concurrent destination-write preservation # SKIP native symlinks unavailable\n'
  printf 'ok - doctor symlink classifications # SKIP native symlinks unavailable\n'
  printf 'ok - doctor internal-link refusal # SKIP native symlinks unavailable\n'
  printf 'ok - doctor UNREADABLE target content # SKIP native symlinks unavailable\n'
  printf 'ok - doctor hook-mode orphan report # SKIP native symlinks unavailable\n'
fi

printf '\n%s passed, %s failed, %s skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
[ "$FAILED" -eq 0 ]
