#!/usr/bin/env bats

# Copyright 2024 Versity Software
# This file is licensed under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#   http:#www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied.  See the License for the
# specific language governing permissions and limitations
# under the License.

source ./tests/env.sh
source ./tests/report.sh
source ./tests/setup_mc.sh
source ./tests/drivers/delete_bucket/delete_bucket_rest.sh
source ./tests/util/util_object.sh
source ./tests/versity.sh

check_secrets_line() {
  if [[ $secrets_line =~ ^(USER_ID_(ADMIN|USERPLUS|USER)_[0-9])= ]]; then
    match=${BASH_REMATCH[1]}
    role=$(echo -n "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')

    if [ -z "${!match}" ]; then
      log 2 "$match secrets parameter missing"
      return 1
    fi
    username_env="${match/USER_ID/USERNAME}"
    password_env="${match/USER_ID/PASSWORD}"
    if [ -z "${!username_env}" ]; then
      log 2 "$username_env secrets parameter missing"
      return 1
    fi
    if [ -z "${!password_env}" ]; then
      log 2 "$password_env secrets parameter missing"
      return 1
    fi
    local user_exists_code=0
    user_exists "${!username_env}" || user_exists_code=$?
    if [ $user_exists_code -eq 2 ]; then
      log 2 "error checking for user existence"
      return 1
    fi
    if [ $user_exists_code -eq 1 ] && ! create_user_versitygw "${!username_env}" "${!password_env}" "$role"; then
      log 2 "error creating user"
      return 1
    fi
  fi
  return 0
}

static_user_versitygw_setup() {
  while read -r secrets_line || [ -n "$secrets_line" ]; do
    if ! check_secrets_line; then
      return 1
    fi
  done < "$SECRETS_FILE"
}

# bats setup function
setup() {
  TEST_ID=$(date +"%Y%m%d-%H%M%S").$(basename "$BATS_TEST_FILENAME").$BATS_TEST_NAME
  export TEST_ID

  source_config_file

  setup_test_log_file

  if [ -n "$TEST_LOG_FILE" ]; then
    printf "\n%s\n\n" "**** $TEST_ID ****" >> "$TEST_LOG_FILE.$TEST_ID"
  fi

  base_setup

  if [ "$RUN_USERS" == "true" ] && [ "$DIRECT" != "true" ] && [ "$CREATE_STATIC_USERS_IF_NONEXISTENT" == "true" ]; then
    if ! static_user_versitygw_setup; then
      log 2 "error setting up static versitygw users"
      return 1
    fi
  fi

  log 4 "Running test $BATS_TEST_NAME"
  if [[ $LOG_LEVEL -ge 5 ]] || [[ -n "$TIME_LOG" ]]; then
    start_time=$(date +%s)
    export start_time
  fi

  if [[ $RUN_S3CMD == true ]]; then
    S3CMD_OPTS=()
    S3CMD_OPTS+=(-c "$S3CMD_CONFIG")
    S3CMD_OPTS+=(--access_key="$AWS_ACCESS_KEY_ID")
    S3CMD_OPTS+=(--secret_key="$AWS_SECRET_ACCESS_KEY")
    S3CMD_OPTS+=(--region="$AWS_REGION")
    export S3CMD_CONFIG S3CMD_OPTS
  fi

  if [[ $RUN_MC == true ]]; then
    check_add_mc_alias
  fi

  export AWS_PROFILE
  log 4 "********** END SETUP **********"
}

teardown_logs() {
  local response

  if [[ $LOG_LEVEL -ge 4 ]] || [[ -n "$TIME_LOG" ]]; then
    teardown_time_log
  fi
  if [[ -e "$TEST_LOG_FILE.$TEST_ID" ]]; then
    echo "********************************** END TEST LOG **********************************" >> "$TEST_LOG_FILE.$TEST_ID"
  fi
  if [[ -e "$COMMAND_LOG" ]]; then
    teardown_command_log
  fi
  if [ -e "$VERSITY_LOG_FILE.$TEST_ID.1" ]; then
    teardown_versity_log 1
  fi
  if [ -e "$VERSITY_LOG_FILE.$TEST_ID.2" ]; then
    teardown_versity_log 2
  fi
  if [ -e "$TEST_LOG_FILE.$TEST_ID" ] && [ "$BATS_TEST_COMPLETED" -ne 1 ]; then
    cat "$TEST_LOG_FILE.$TEST_ID"
  fi
  main_log_cleanup
}

teardown_time_log() {
  end_time=$(date +%s)
  total_time=$((end_time - start_time))
  log 4 "Total test time: $total_time"
  if [[ -n "$TIME_LOG" ]]; then
    if ! echo "$BATS_TEST_NAME: ${total_time}s" >> "$TIME_LOG"; then
      log 3 "unable to write to '$TIME_LOG', check permissions"
      return 1
    fi
  fi
  return 0
}

teardown_command_log() {
  echo "**********************************************************************************" >> "$COMMAND_LOG"
  if [ -e "$TEST_LOG_FILE"."$TEST_ID" ]; then
    cat "$COMMAND_LOG" >> "$TEST_LOG_FILE"."$TEST_ID"
  elif [ "$BATS_TEST_COMPLETED" -ne 1 ]; then
    cat "$COMMAND_LOG"
  fi
  if ! delete_command_log; then
    log 2 "error deleting command log"
    return 1
  fi
  return 0
}

teardown_versity_log() {
  if ! check_param_count "versitygw process ID" 1 $#; then
    return 1
  fi
  echo "**********************************************************************************" >> "$VERSITY_LOG_FILE.$TEST_ID.$1"
  if [ -e "$TEST_LOG_FILE"."$TEST_ID" ]; then
    cat "$VERSITY_LOG_FILE.$TEST_ID.$1" >> "$TEST_LOG_FILE.$TEST_ID"
  elif [ "$BATS_TEST_COMPLETED" -ne 1 ]; then
    cat "$VERSITY_LOG_FILE.$TEST_ID.$1"
  fi
  if ! response=$(rm "$VERSITY_LOG_FILE.$TEST_ID.$1" 2>&1); then
    log 3 "error deleting log file '$VERSITY_LOG_FILE.$TEST_ID.$1': $response"
  fi
  return 0
}

# bats teardown function
teardown() {
  local response proc_status_one proc_status_two

  response=$(check_versity_process_status)
  read -r proc_status_one proc_status_two <<< "$response"

  if [ "$proc_status_one" == "none" ] || [[ ( "$proc_status_one" == "running" ) && (( "$proc_status_two" == "none") || ( "$proc_status_two" == "running")) ]]; then
    bucket_and_user_cleanup
  fi
  if [ "$proc_status_one" == "running" ]; then
    stop_versity_process "$VERSITYGW_PID_1"
  fi
  if [ "$proc_status_two" == "running" ]; then
    stop_versity_process "$VERSITYGW_PID_2"
  fi
  remove_test_file_folder_if_desired
  teardown_logs
}

bucket_and_user_cleanup() {
  log 4 "********** BEGIN TEARDOWN **********"
  if [ "$DELETE_BUCKETS_AFTER_TEST" != "false" ] && ! cleanup_buckets; then
    log 3 "error cleaning up buckets after test"
    return 1
  fi
  if [ "$SKIP_USERS_TESTS" != "true" ]; then
    if [ -n "$USERNAME_ONE" ]; then
      if user_exists "$USERNAME_ONE" && ! delete_user "$USERNAME_ONE"; then
        log 3 "error deleting user $USERNAME_ONE"
      fi
    fi
    if [ -n "$USERNAME_TWO" ]; then
      if user_exists "$USERNAME_TWO" && ! delete_user "$USERNAME_TWO"; then
        log 3 "error deleting user $USERNAME_TWO"
      fi
    fi
  fi
  if [ "$AUTOGENERATE_USERS" == "true" ] && ! delete_autogenerated_users; then
    log 3 "error deleting autocreated users"
  fi
  return 0
}
