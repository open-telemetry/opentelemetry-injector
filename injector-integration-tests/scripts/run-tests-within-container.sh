#!/usr/bin/env sh
# shellcheck disable=SC2059

# Copyright The OpenTelemetry Authors
# SPDX-License-Identifier: Apache-2.0

set -euo noglob

home_directory=$(pwd)

# Remove the conf.d drop-in files, so that a test case can exercise a single configuration file in isolation.
# This script runs with noglob, so pathname expansion is enabled just for this one pattern and switched off again
# right after. An unmatched pattern is left as-is by the shell, which rm -f ignores along with a missing directory.
remove_conf_d_drop_ins() {
  set +f
  rm -f /etc/opentelemetry/injector/conf.d/*.conf
  set -f
}

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

if [ -z "${EXPECTED_CPU_ARCHITECTURE:-}" ]; then
  echo "EXPECTED_CPU_ARCHITECTURE is not set for $0."
  exit 1
fi

if [ -z "${LIBC_FLAVOR:-}" ]; then
  echo "LIBC_FLAVOR is not set for $0."
  exit 1
fi

arch=$(uname -m)
arch_exit_code=$?
if [ $arch_exit_code != 0 ]; then
  printf "${RED}verifying CPU architecture failed:${NC}\n"
  echo "exit code: $arch_exit_code"
  echo "output: $arch"
  exit 1
elif [ "$arch" != "$EXPECTED_CPU_ARCHITECTURE" ]; then
  printf "${RED}verifying CPU architecture failed:${NC}\n"
  echo "expected: $EXPECTED_CPU_ARCHITECTURE"
  echo "actual:   $arch"
  exit 1
else
  printf "verifying CPU architecture %s successful\n" "$EXPECTED_CPU_ARCHITECTURE"
fi

injector_binary=/injector/libotelinject.so
if [ ! -f $injector_binary ]; then
  printf "${RED}error: %s does not exist, not running any tests.${NC}\n" "$injector_binary"
  exit 1
fi

exit_code=0

# Set by run_test_case_stderr_must_not_contain for the duration of one test case.
forbidden_stderr_substring=""

# Collects the labels of all failed test cases, one per line, so that they can be listed at the end of the test set.
failed_test_cases=""

# Marks the test set as failed and remembers the label of the failed test case for the summary at the end of the test
# set.
record_failed_test_case() {
  exit_code=1
  failed_test_cases="$failed_test_cases$1
"
}

# Runs one test case. Usage:
#
#   run_test_case $test_case_label $working_dir $test_app_command $expected_output $env_vars
#
# - test_case_label: a human readable phrase describing the test case
# - working_dir: the working directory for the test case
# - test_app_command: the test app executable to run, plus (optionally) additional command line arguments that will be passed on to
#   the test app
# - expected_output: The app's output will be compared to this string, the test case is deemed successful if the exit
#   code is zero and the app's output matches this string
# - env_vars (optional): Set additional environment variables like NODE_OPTIONS or OTEL_RESOURCE_ATTRIBUTES when running
#   the test
# - expected_stderr (optional): If provided, the test will also assert that the process's stderr output matches this
#   value exactly. If not provided, stderr is not checked.
#
# See also run_test_case_stderr_must_not_contain.
# shellcheck disable=SC2317
run_test_case() {
  test_case_label=$1
  working_dir=$2
  test_app_command=$3
  expected=$4
  env_vars=${5:-}
  if [ $# -ge 6 ]; then
    check_stderr=true
    expected_stderr=$6
  else
    check_stderr=false
    expected_stderr=""
  fi

  if [ -n "${TEST_CASES:-}" ]; then
    # Only run test case if there is an _exact match_ for the test case label in the comma-separated list $TEST_CASES.
    IFS=,
    # shellcheck disable=SC2086
    set -- $TEST_CASES""

    run_this_test_case="false"
    for selected_test_case in "$@"; do
      if [ "$test_case_label" = "$selected_test_case" ]; then
        run_this_test_case="true"
      fi
    done
    if [ "$run_this_test_case" != "true" ]; then
      echo "- skipping test case \"$test_case_label\""
      return
    fi
  fi
  if [ -n "${TEST_CASES_CONTAINING:-}" ]; then
    # Only run test case if the test case label contains one of the strings from the comma-separated list
    # $TEST_CASES_CONTAINING as a substring.
    IFS=,
    # shellcheck disable=SC2086
    set -- $TEST_CASES_CONTAINING""
    run_this_test_case="false"
    for selected_test_case in "$@"; do
      set +e
      match=$(expr "$test_case_label" : ".*$selected_test_case.*")
      set -e
      if [ "$match" -gt 0 ]; then
        run_this_test_case="true"
      fi
    done
    if [ "$run_this_test_case" != "true" ]; then
      echo "- skipping test case \"$test_case_label\""
      return
    fi
  fi

  # Ensure each test starts from a clean state.
  scripts/reset-config-file-directory.sh

  set +e
  match=$(expr "$test_case_label" : ".*default configuration file.*")
  set -e
  if [ "$match" -gt 0 ]; then
    echo "providing configuration file at default location /etc/opentelemetry/injector/injector.conf for test case \"$test_case_label\""
    cp common/injector.conf /etc/opentelemetry/injector/injector.conf
    # Remove conf.d drop-in files so the main configuration file is tested in isolation.
    remove_conf_d_drop_ins
  fi

  set +e
  match=$(expr "$test_case_label" : ".*configuration file at a custom location.*")
  set -e
  if [ "$match" -gt 0 ]; then
    # Remove conf.d drop-in files so the custom configuration file is tested in isolation.
    remove_conf_d_drop_ins
  fi

  set +e
  match=$(expr "$test_case_label" : ".*include paths filter.*")
  set -e
  if [ "$match" -gt 0 ]; then
    echo "providing include paths filter configuration file at /etc/opentelemetry/injector/injector.conf for test case \"$test_case_label\""
    cp injector.exclude-nogetenv.conf /etc/opentelemetry/injector/injector.conf
  fi

  set +e
  match=$(expr "$test_case_label" : ".*env file.*")
  set -e
  if [ "$match" -gt 0 ]; then
    echo "providing env file at /etc/opentelemetry/injector/default_env.conf for test case \"$test_case_label\""
    cp common/default_env.conf /etc/opentelemetry/injector/default_env.conf
  else
    echo "providing empty env file at /etc/opentelemetry/injector/default_env.conf for test case \"$test_case_label\""
    touch /etc/opentelemetry/injector/default_env.conf
  fi

  set +e
  match1=$(expr "$test_case_label" : ".*the additional deps directory exists.*")
  match2=$(expr "$test_case_label" : ".*the shared store directory exists.*")
  set -e
  if [ "$match1" -gt 0 ] || [ "$match2" -gt 0 ]; then
    echo "creating .NET additional deps and shared store directories for test case \"$test_case_label\""
    scripts/create-sdk-dummy-files-dotnet-optional.sh
  fi

  if [ -n "$forbidden_stderr_substring" ]; then
    capture_stderr=true
  else
    capture_stderr=$check_stderr
  fi

  cd "$working_dir"
  if [ "$TEST_SET" = binary-validation.tests ]; then
    full_command=""
  else
    full_command="LD_PRELOAD=""$injector_binary"" OTEL_INJECTOR_K8S_NAMESPACE_NAME=my-namespace OTEL_INJECTOR_K8S_POD_NAME=my-pod OTEL_INJECTOR_K8S_POD_UID=275ecb36-5aa8-4c2a-9c47-d8bb681b9aff OTEL_INJECTOR_K8S_CONTAINER_NAME=test-app"
  fi
  if [ "${VERBOSE:-}" = "true" ]; then
    # add OTEL_INJECTOR_LOG_LEVEL=debug to the list of env vars to see debug output from the injector.
    full_command="$full_command OTEL_INJECTOR_LOG_LEVEL=debug"
  fi
  if [ "$env_vars" != "" ]; then
    full_command=" $full_command $env_vars"
  fi
  full_command=" $full_command $test_app_command"
  set +e
  if [ "$capture_stderr" = "true" ]; then
    stderr_file=$(mktemp)
    test_output=$(eval "$full_command" 2>"$stderr_file")
    test_exit_code=$?
    test_stderr=$(cat "$stderr_file")
    rm -f "$stderr_file"
  else
    test_output=$(eval "$full_command")
    test_exit_code=$?
    test_stderr=""
  fi
  cd "$home_directory"
  set -e
  if [ $test_exit_code != 0 ]; then
    printf "${RED}test \"%s\" crashed:${NC}\n" "$test_case_label"
    echo "test command: $full_command"
    echo "received exit code: $test_exit_code"
    echo "output: $test_output"
    echo "--- end of output"
    record_failed_test_case "$test_case_label (crashed)"
  elif [ "$test_output" != "$expected" ]; then
    printf "${RED}test \"%s\" failed:${NC}\n" "$test_case_label"
    echo "test command: $full_command"
    echo "expected: $expected"
    echo "actual:   $test_output"
    echo "--- end of output"
    record_failed_test_case "$test_case_label"
  elif [ "$check_stderr" = "true" ] && [ "$test_stderr" != "$expected_stderr" ]; then
    printf "${RED}test \"%s\" failed (stderr mismatch):${NC}\n" "$test_case_label"
    echo "test command: $full_command"
    echo "expected stderr: $expected_stderr"
    echo "actual stderr:   $test_stderr"
    echo "--- end of output"
    record_failed_test_case "$test_case_label (stderr mismatch)"
  elif [ -n "$forbidden_stderr_substring" ] && stderr_contains "$test_stderr" "$forbidden_stderr_substring"; then
    printf "${RED}test \"%s\" failed (stderr contains forbidden content):${NC}\n" "$test_case_label"
    echo "test command: $full_command"
    echo "stderr must not contain: $forbidden_stderr_substring"
    echo "actual stderr:   $test_stderr"
    echo "--- end of output"
    record_failed_test_case "$test_case_label (stderr contains forbidden content)"
  else
    printf "${GREEN}test \"%s\" successful${NC}\n" "$test_case_label"
    if [ "${VERBOSE:-}" = "true" ]; then
      echo "test command: $full_command"
      echo "output: $test_output"
      echo "--- end of output"
    fi
  fi
}

# Runs one test case like run_test_case, and additionally asserts that the process's stderr output does not contain the
# given substring. Usage:
#
#   run_test_case_stderr_must_not_contain $forbidden_stderr_substring $test_case_label $working_dir $test_app_command \
#     $expected_output $env_vars
#
# - forbidden_stderr_substring: the test case fails if the process's stderr output contains this string
# - all other arguments: see run_test_case (expected_stderr is not supported, since an exact match on stderr already
#   implies that stderr does not contain anything else)
# The function is only invoked from the test set files sourced below.
# shellcheck disable=SC2317,SC2329
run_test_case_stderr_must_not_contain() {
  forbidden_stderr_substring=$1
  shift
  run_test_case "$@"
  forbidden_stderr_substring=""
}

# Returns successfully if the first argument contains the second argument as a substring.
stderr_contains() {
  case "$1" in
    *"$2"*) return 0 ;;
    *) return 1 ;;
  esac
}

# shellcheck source=injector-integration-tests/tests/default.tests
. "tests/${TEST_SET:-default.tests}"

if [ $exit_code != 0 ]; then
  echo
  printf "${RED}Test cases with failures in test set %s:${NC}\n" "${TEST_SET:-default.tests}"
  printf '%s' "$failed_test_cases" | while IFS= read -r failed_test_case; do
    printf "${RED}- %s${NC}\n" "$failed_test_case"
  done
fi

exit $exit_code

