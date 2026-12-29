#!/bin/bash
# ci-hang-capture.sh COMMAND...: run COMMAND and, when a test in it stops
# making progress, save what its processes are doing in ./hang.txt (#694).
#
# Progress is a change in the test programs' temp folders, .zig-cache/tmp here
# and in /dev/shm, where build.zig runs some of them. A capture is made
# after 5 minutes without one, at most three times, and once after 55 minutes,
# shortly before the CI step's limit. COMMAND is never stopped here, so a slow
# test can still pass; the exit code is COMMAND's.
#
# A capture holds each process's command line, threads, system calls, stacks
# and open files, the machine's file locks and a listing of the temp folder.
# It holds no environment variables. Linux only.
set -u
stall=${HANG_STALL_SECONDS:-300}
late=${HANG_LATE_SECONDS:-3300}
tmp=(.zig-cache/tmp /dev/shm/.zig-cache/tmp)
sudo=$(sudo -n true 2>/dev/null && echo "sudo -n")

# A session of its own, so that every process of COMMAND can be found.
setsid "$@" &
command=$!
trap 'kill -TERM -- "-$command" 2>/dev/null' INT TERM

capture() {
  echo "#### $(date -u +%T) $1"
  local pid task
  for pid in $(ps -e -o pid=,sid= | awk -v sid="$command" '$2 == sid { print $1 }'); do
    echo "== $pid $(tr '\0' ' ' < "/proc/$pid/cmdline" | cut -c1-200)"
    ps -L -o tid=,stat=,etime=,time=,wchan= -p "$pid"
    $sudo ls -l "/proc/$pid/fd"
    for task in "/proc/$pid/task/"*; do
      echo "-- $task: syscall $($sudo cat "$task/syscall")"
      $sudo cat "$task/stack"
    done
    $sudo timeout 60 eu-stack -p "$pid"
  done
  echo "== file locks"
  cat /proc/locks
  for folder in "${tmp[@]}"; do
    echo "== $folder"
    ls -laR "$folder" | head -200
  done
}

save() {
  echo "ci-hang-capture: $1; saving the processes' state in hang.txt"
  # Only now, so that a run without a stall installs nothing.
  if ! command -v eu-stack >/dev/null && [ -n "$sudo" ]; then
    timeout 180 $sudo apt-get install -y elfutils >/dev/null 2>&1
  fi
  capture "$1" >> hang.txt 2>&1
}

started=$SECONDS
changed=$SECONDS
seen=
stalls=0
while kill -0 "$command" 2>/dev/null; do
  sleep 2
  now=$(ls "${tmp[@]}" 2>/dev/null | grep -v ':$')
  # Nothing to watch while the tests are still being built.
  if [ "$now" != "$seen" ] || [ -z "$now" ]; then
    seen=$now
    changed=$SECONDS
  fi
  if [ "$stalls" -lt 3 ] && [ $((SECONDS - changed)) -ge "$stall" ]; then
    stalls=$((stalls + 1))
    save "no progress for $((SECONDS - changed)) s"
    changed=$SECONDS
  fi
  if [ "$late" -gt 0 ] && [ $((SECONDS - started)) -ge "$late" ]; then
    late=0
    save "still running after $((SECONDS - started)) s"
  fi
done
wait "$command"
