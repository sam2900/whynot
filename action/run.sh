#!/usr/bin/env bash
# Runs the command given to the GitHub Action once, as a run step would. Only if
# it fails, downloads whynot and adds a report to the job's summary. Nothing
# here may change the command's exit code. Written for bash 3.2, which Macs have.
#
# Setting a variable that came from the environment changes it for the command
# too. So every variable here starts with _whynot_, or is local to a function.
_whynot_shellopts=
case $(declare -p SHELLOPTS) in "declare -"*x*" SHELLOPTS="*) _whynot_shellopts=$SHELLOPTS ;; esac
set -u

_whynot_run=${WHYNOT_RUN-}
_whynot_setup=${WHYNOT_SETUP-}
_whynot_workdir=${WHYNOT_WORKDIR-}
_whynot_version=${WHYNOT_VERSION-}
_whynot_program=${WHYNOT_PATH-}
unset WHYNOT_RUN WHYNOT_SETUP WHYNOT_WORKDIR WHYNOT_VERSION WHYNOT_PATH

if [ -z "${_whynot_run//[[:space:]]/}" ]; then
  echo "::error::whynot: the run input is empty."
  exit 2
fi
case $_whynot_setup in
  '' | /*) ;;
  *) _whynot_setup=${GITHUB_WORKSPACE:-$PWD}/$_whynot_setup ;;
esac
case $_whynot_workdir in
  '' | /*) ;;
  *) _whynot_workdir=./$_whynot_workdir ;; # so that "-" is a folder, and CDPATH does not count
esac
case $_whynot_program in
  /*) ;;
  */*) _whynot_program=${GITHUB_WORKSPACE:-$PWD}/$_whynot_program ;; # a plain name is looked up in PATH
esac
if [ -n "$_whynot_workdir" ] && ! cd "$_whynot_workdir"; then
  echo "::error::whynot: cannot go to the working-directory."
  exit 1
fi

# If there is nowhere to work, run without a report but still set the outputs.
if _whynot_tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/whynot.XXXXXX"); then
  trap 'rm -rf "$_whynot_tmp"' EXIT
fi
if [ -n "$_whynot_tmp" ] && printf '%s\n' "$_whynot_run" >"$_whynot_tmp/run.sh"; then
  set -- "$_whynot_tmp/run.sh"
else
  set -- -c "$_whynot_run"
fi

# A command can write its own outputs, even an unfinished line or block.
# Give it a separate file so only this action sets the runner's outputs.
_whynot_output=${GITHUB_OUTPUT-}
if [ -n "$_whynot_output" ]; then
  if [ -n "$_whynot_tmp" ] && : >"$_whynot_tmp/command-outputs"; then
    GITHUB_OUTPUT=$_whynot_tmp/command-outputs
  else
    GITHUB_OUTPUT=/dev/null
  fi
fi

# Keep a copy of the output for the report, while still showing it live.
_whynot_out=/dev/stdout
_whynot_copier=
if [ -n "$_whynot_tmp" ] && mkfifo "$_whynot_tmp/pipe"; then
  tee "$_whynot_tmp/output" <"$_whynot_tmp/pipe" &
  _whynot_copier=$!
  _whynot_out=$_whynot_tmp/pipe
fi

# Cancelling a job signals only this script, so pass the signal on. Job control
# is on for one line because without it a background command ignores Ctrl-C.
_whynot_cancelled=
set -m
if [ -n "$_whynot_copier" ]; then
  env ${_whynot_shellopts:+"SHELLOPTS=$_whynot_shellopts"} bash -e "$@" <&0 >"$_whynot_out" 2>&1 &
else
  env ${_whynot_shellopts:+"SHELLOPTS=$_whynot_shellopts"} bash -e "$@" <&0 &
fi
_whynot_child=$!
set +m
trap '_whynot_cancelled=1; kill -INT "$_whynot_child" 2>/dev/null' INT
trap '_whynot_cancelled=1; kill -TERM "$_whynot_child" 2>/dev/null' TERM
while :; do
  wait "$_whynot_child"
  _whynot_code=$?
  kill -0 "$_whynot_child" 2>/dev/null || break
done
trap - INT TERM

# Let the copy finish. A program the command left running can hold the pipe
# open for as long as it likes, so do not wait for that.
if [ -n "$_whynot_copier" ]; then
  # Go by the clock: on a busy Mac, each sleep can take far longer than it says.
  _whynot_give_up=$((SECONDS + 3))
  while kill -0 "$_whynot_copier" 2>/dev/null && [ "$SECONDS" -lt "$_whynot_give_up" ]; do
    sleep 0.05
  done
fi

# Downloads the release and checks it against that release's checksums.txt.
download() {
  local os arch name url want got f
  [[ $_whynot_version =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || {
    echo "whynot: the version input must look like v1.2.3"
    return 1
  }
  case ${RUNNER_OS-} in Linux) os=linux ;; macOS) os=darwin ;; *) return 1 ;; esac
  case ${RUNNER_ARCH-} in X64) arch=amd64 ;; ARM64) arch=arm64 ;; *) return 1 ;; esac
  name=whynot-$os-$arch
  url=https://github.com/thecodeworm/whynot/releases/download/$_whynot_version
  for f in "$name" checksums.txt; do
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
      -o "$_whynot_tmp/$f" "$url/$f" || return 1
  done
  want=$(awk -v f="$name" '$2 == f { print $1 }' "$_whynot_tmp/checksums.txt")
  if command -v sha256sum >/dev/null; then
    got=$(sha256sum <"$_whynot_tmp/$name")
  else
    got=$(shasum -a 256 <"$_whynot_tmp/$name")
  fi
  if [ -z "$want" ] || [ "${got%% *}" != "$want" ]; then
    echo "whynot: the download does not match its checksum, so it was not run."
    return 1
  fi
  chmod +x "$_whynot_tmp/$name" && _whynot_program=$_whynot_tmp/$name
}

# Says why there is no report, in the log and on the summary page.
no_report() {
  echo "::warning::whynot: $1"
  [ -n "${GITHUB_STEP_SUMMARY-}" ] || return 0
  printf '## whynot: the command failed (exit %s)\n\nNo report: %s\n\n' "$_whynot_code" "$1" >>"$GITHUB_STEP_SUMMARY"
}

report() {
  [ -n "$_whynot_tmp" ] || return 0
  [ -n "${GITHUB_STEP_SUMMARY-}" ] || [ -n "$_whynot_output" ] || return 0
  # Workflow commands only work at the start of a line.
  if [ -n "$(tail -c 1 "$_whynot_tmp/output" 2>/dev/null)" ]; then echo; fi
  # The command can leave an unfinished line there, which would swallow the heading.
  if [ -s "${GITHUB_STEP_SUMMARY-}" ]; then printf '\n\n' >>"$GITHUB_STEP_SUMMARY"; fi
  if [ -z "$_whynot_program" ] && ! download; then
    no_report "could not download and check whynot."
    return
  fi
  [ -f "$_whynot_tmp/output" ] || : >"$_whynot_tmp/output"
  # Older releases can still write the report without --clue-file.
  set -- summary --exit "$_whynot_code" --setup "$_whynot_setup"
  if [ -n "$_whynot_output" ] && "$_whynot_program" "$@" --clue-file "$_whynot_tmp/clue" \
    "$_whynot_tmp/output" >"$_whynot_tmp/report.md" 2>/dev/null; then
    _whynot_clue=$(<"$_whynot_tmp/clue")
  elif ! "$_whynot_program" "$@" "$_whynot_tmp/output" >"$_whynot_tmp/report.md"; then
    no_report "this whynot program could not write one."
    return
  fi
  [ -n "${GITHUB_STEP_SUMMARY-}" ] || return 0
  cat "$_whynot_tmp/report.md" >>"$GITHUB_STEP_SUMMARY" &&
    echo "whynot: the report is on the job's summary page."
}

outputs() {
  [ -n "$_whynot_output" ] || return 0
  local marker="whynot_${RANDOM}_${RANDOM}_${RANDOM}_${RANDOM}"
  # Never let text from the command start another output or end the block.
  case $_whynot_clue in
    *$'\r'* | *$'\n'* | "$marker") _whynot_clue= ;;
  esac
  printf 'exit-code=%s\nclue<<%s\n%s\n%s\n' "$_whynot_code" "$marker" "$_whynot_clue" "$marker" >>"$_whynot_output"
}

(
  _whynot_clue=
  if [ "$_whynot_code" != 0 ] && [ -z "$_whynot_cancelled" ]; then report; fi
  outputs
) || true
exit "$_whynot_code"
