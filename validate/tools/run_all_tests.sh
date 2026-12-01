#!/bin/bash
# Runs every test of the checkout with the Python of a virtualenv (CI or by hand):
#   1. nanopb's own suite        (tests/, SCons)
#   2. validate Python tests     (python validate/nanopb_validate test --py)
#   3. validate C tests          (python validate/nanopb_validate test --c, SCons)
# Exit status: 0 only if every group passed.
#
# Put it anywhere in the checkout (the root or validate/tools/): it finds the root
# (the folder with tests/SConstruct and validate/) from its own location.
#
# Settings (environment; Bamboo passes plan variables as bamboo_<name>):
#   VENV_DIR             the virtualenv, any name and place (default: a folder of the
#                        checkout root that is one, i.e. has pyvenv.cfg; none: python3
#                        on PATH)
#   bamboo_VERBOSE_LOGS  true: print every group's full output (default false;
#                        failed groups are always printed)
#   RUN_NANOPB=false / RUN_VALIDATE_PY=false / RUN_VALIDATE_C=false  skip a group
#   SCONS_ARGS           extra SCons arguments for both SCons groups (e.g. CC=gcc-12)
#   INSTALL_DEPS=false   do not pip-install missing protobuf / grpcio-tools / scons
#                        (/ ziglang on Windows); WHEELS_DIR=<pkg>/wheels installs them
#                        from that folder without internet
#
# Windows (Git Bash): the same command. Without gcc on PATH the C compiler is zig from
# pip (ziglang): the SCons groups get gcc-named zig shims on PATH (only they: the Python
# tests start the compiler themselves) and TOOLS=mingw (SCons would look for MSVC).
# nanopb's own suite is skipped on Windows unless RUN_NANOPB=true: about 15 of its
# targets fail there because of the toolchain, not the code (validate/docs/testing.md).

set -u
set -o pipefail

# --- Locations ---
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$script_dir
while [ "$root" != "/" ] && ! { [ -f "$root/tests/SConstruct" ] && [ -d "$root/validate" ]; }; do
    root=$(dirname "$root")
done
if [ ! -f "$root/tests/SConstruct" ]; then
    echo "Error: no nanopb checkout (tests/SConstruct + validate/) above $script_dir"
    exit 1
fi

build_id=${bamboo_buildNumber:-local}
build_time=$(date +%Y-%m-%d_%H-%M-%S)
VERBOSE_LOGS=${bamboo_VERBOSE_LOGS:-${VERBOSE_LOGS:-false}}
LOG_DIR=$(mktemp -d)
trap 'rm -rf "$LOG_DIR"' EXIT

# --- Python: the virtualenv's, never whatever 'scons' happens to be on PATH ---
windows=false
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=true ;; esac

venv=${VENV_DIR:-}
if [ -n "$venv" ] && $windows && command -v cygpath >/dev/null; then
    venv=$(cygpath -u "$venv")          # C:\venvs\py311 -> /c/venvs/py311
fi
if [ -z "$venv" ]; then
    # Any folder of the root that is a virtualenv (has pyvenv.cfg), whatever its name.
    for cfg in "$root"/*/pyvenv.cfg "$root"/.*/pyvenv.cfg; do
        dir=$(dirname "$cfg")
        case $(basename "$dir") in .|..) continue ;; esac
        if [ -f "$cfg" ] && { [ -x "$dir/bin/python" ] || [ -x "$dir/Scripts/python.exe" ]; }; then
            venv=$dir
            break
        fi
    done
fi
if [ -n "$venv" ]; then
    if [ -f "$venv/bin/activate" ]; then
        # shellcheck disable=SC1091
        . "$venv/bin/activate"
    elif [ -f "$venv/Scripts/activate" ]; then
        # shellcheck disable=SC1091
        . "$venv/Scripts/activate"
    else
        echo "Error: $venv is not a virtualenv (no bin/activate)"
        exit 1
    fi
    # Activation puts the venv first on PATH: nanopb's generator/protoc
    # ('#!/usr/bin/env python3') then runs with the venv's protobuf too.
fi
PYTHON=
for name in python3 python; do
    candidate=$(command -v "$name") || continue
    # A name that only exists (Windows' Store stub) is not a Python.
    if "$candidate" -c "import sys; sys.exit(sys.version_info < (3, 6))" >/dev/null 2>&1; then
        PYTHON=$candidate
        break
    fi
done
if [ -z "$PYTHON" ]; then
    echo "Error: no python3 (set VENV_DIR to your virtualenv)"
    exit 1
fi
echo "Python: $PYTHON ($("$PYTHON" --version 2>&1))${venv:+ from virtualenv $venv}"

# --- Dependencies, into that Python ---
missing=()
"$PYTHON" -c "import google.protobuf" 2>/dev/null || missing+=(protobuf)
"$PYTHON" -c "import grpc_tools.protoc" 2>/dev/null || missing+=(grpcio-tools)
"$PYTHON" -c "import SCons" 2>/dev/null || missing+=(scons)
use_zig=false
if $windows && ! command -v gcc >/dev/null; then
    use_zig=true
    "$PYTHON" -c "import ziglang" 2>/dev/null || missing+=(ziglang)
fi
if [ ${#missing[@]} -gt 0 ]; then
    if [ "${INSTALL_DEPS:-true}" = "true" ]; then
        pip_from=()
        [ -n "${WHEELS_DIR:-}" ] && pip_from=(--no-index --find-links "$WHEELS_DIR")
        echo "Installing into $PYTHON: ${missing[*]}${WHEELS_DIR:+ (from $WHEELS_DIR)}"
        "$PYTHON" -m pip install ${pip_from[@]+"${pip_from[@]}"} "${missing[@]}" \
            || { echo "Error: pip install ${missing[*]} failed."; exit 1; }
    else
        echo "Error: missing Python packages: ${missing[*]} (pip install them into $PYTHON)"
        exit 1
    fi
fi

if [ "$VERBOSE_LOGS" = "true" ]; then
    echo "Verbose logging is ENABLED - every test group's output is printed."
fi
echo "Starting Build Process | ID: $build_id | Time: $build_time | Root: $root"

# --- The SCons groups' compiler ---
scons_args=${SCONS_ARGS:-}
scons_path=$PATH
if $windows; then
    # SCons looks for MSVC on Windows; gcc (MinGW) and the zig shims are mingw-style.
    case " $scons_args " in *" TOOLS="*) ;; *) scons_args="TOOLS=mingw $scons_args" ;; esac
    if $use_zig; then
        shims="$LOG_DIR/zigshims"
        if ! "$PYTHON" "$root/validate/tests/windows_zig_shims.py" "$shims" > "$LOG_DIR/shims.log" 2>&1; then
            echo "Error: could not create the zig compiler shims:"; cat "$LOG_DIR/shims.log"; exit 1
        fi
        scons_path="$shims:$PATH"
        echo "C compiler for SCons: zig $("$PYTHON" -m ziglang version 2>/dev/null) (gcc-named shims)"
    fi
    if [ -z "${RUN_NANOPB:-}" ]; then
        RUN_NANOPB=false
        echo "nanopb's own suite: skipped on Windows (RUN_NANOPB=true runs it; ~15 targets fail there)"
    fi
fi

# --- Running one group ---
failed=()
run_group() {   # run_group <name> <command...>
    local name=$1; shift
    local log="$LOG_DIR/$name.log"
    local start=$SECONDS status
    if [ "$1" = env ]; then
        echo "=== $name: ${*:3}"         # without "env PATH=<the whole PATH>"
    else
        echo "=== $name: $*"
    fi
    if [ "$VERBOSE_LOGS" = "true" ]; then
        "$@" 2>&1 | tee "$log"
    else
        "$@" > "$log" 2>&1
    fi
    status=$?
    if [ $status -eq 0 ]; then
        echo "PASSED $name ($((SECONDS - start)) s)"
    else
        echo "FAILED $name (exit $status, $((SECONDS - start)) s):"
        [ "$VERBOSE_LOGS" = "true" ] || cat "$log"
        failed+=("$name")
    fi
}

# shellcheck disable=SC2086
if [ "${RUN_NANOPB:-true}" = "true" ]; then
    # No -j: nanopb's harness changes directory while it builds.
    run_group nanopb-tests env PATH="$scons_path" "$PYTHON" -m SCons -C "$root/tests" $scons_args
fi
if [ "${RUN_VALIDATE_PY:-true}" = "true" ]; then
    run_group validate-py "$PYTHON" "$root/validate/nanopb_validate" test --py
fi
if [ "${RUN_VALIDATE_C:-true}" = "true" ]; then
    # shellcheck disable=SC2086
    run_group validate-c env PATH="$scons_path" "$PYTHON" "$root/validate/nanopb_validate" test --c $scons_args
fi

# --- Clean the SCons build outputs (only after a fully green run: keep them to debug a failure) ---
if [ ${#failed[@]} -eq 0 ]; then
    clean_log="$LOG_DIR/clean.log"
    # shellcheck disable=SC2086
    if env PATH="$scons_path" "$PYTHON" -m SCons -C "$root/tests" -c $scons_args > "$clean_log" 2>&1 \
        && { [ "${RUN_VALIDATE_C:-true}" != "true" ] \
             || env PATH="$scons_path" "$PYTHON" -m SCons -C "$root/validate/tests/c" -c $scons_args >> "$clean_log" 2>&1; }; then
        echo "SCons build outputs cleaned."
    else
        echo "SCons clean failed (the tests passed):"
        cat "$clean_log"
    fi
    echo "All test groups PASSED."
    exit 0
fi

echo "FAILED groups: ${failed[*]}"
exit 1
