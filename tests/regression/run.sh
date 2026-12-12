#!/usr/bin/env bash
# Regression tests for the audit findings. Each test asserts the correct
# behavior, so a FAIL means the bug is still there.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 2

if [ -n "${REDUB:-}" ]; then
    :
elif [ -x build/redub.exe ]; then
    REDUB="$ROOT/build/redub.exe"
elif [ -x build/redub ]; then
    REDUB="$ROOT/build/redub"
elif command -v redub >/dev/null 2>&1; then
    REDUB="$(command -v redub)"
else
    echo "redub binary not found. Build it or set REDUB=/path/to/redub"
    exit 2
fi

WINDOWS=0
EXE=""
if command -v cmd.exe >/dev/null 2>&1 || uname -s 2>/dev/null | grep -qiE 'mingw|msys|cygwin'; then
    WINDOWS=1
    EXE=".exe"
fi

if command -v timeout >/dev/null 2>&1; then
    HAVE_TIMEOUT=1
    run_limited() { local secs=$1; shift; timeout "$secs" "$@"; }
else
    HAVE_TIMEOUT=0
    run_limited() { shift; "$@"; }
fi

mkdir -p build
WORK="$(mktemp -d "$ROOT/build/regression.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

SUFFIX=$$
PASSED=0
SKIPPED=0
FAILED=0
FAILED_NAMES=()

pass()  { PASSED=$((PASSED + 1));  printf 'PASS  %s\n' "$1"; }
skip()  { SKIPPED=$((SKIPPED + 1)); printf 'SKIP  %s: %s\n' "$1" "$2"; }
fail()  { FAILED=$((FAILED + 1)); FAILED_NAMES+=("$1"); printf 'FAIL  %s: %s\n' "$1" "$2"; }
detail(){ tr '\n' ' ' < "$1" | cut -c1-240; }

redub_in() {
    local dir=$1 secs=$2 log=$3
    shift 3
    ( cd "$dir" && run_limited "$secs" "$REDUB" "$@" ) >"$log" 2>&1
}

artifact() {
    local dir=$1 name=$2
    if [ -f "$dir/build/$name.exe" ]; then
        echo "$dir/build/$name.exe"
    elif [ -f "$dir/build/$name" ]; then
        echo "$dir/build/$name"
    fi
}

winpath() {
    if command -v wslpath >/dev/null 2>&1; then
        wslpath -w "$1"
    elif command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$1"
    else
        echo "$1"
    fi
}

redub_with_dub_home() {
    local dir=$1 home=$2 log=$3
    shift 3
    if [ "$WINDOWS" -eq 1 ]; then
        local wdir whome wredub bat
        wdir="$(winpath "$dir")"
        whome="$(winpath "$home")"
        wredub="$(winpath "$REDUB")"
        bat="$dir/run_redub.bat"
        printf '@echo off\r\nset "DUB_HOME=%s"\r\ncd /d "%s"\r\n"%s" %s\r\n' \
            "$whome" "$wdir" "$wredub" "$*" > "$bat"
        cmd.exe /c "$(winpath "$bat")" >"$log" 2>&1
    else
        ( cd "$dir" && DUB_HOME="$home" "$REDUB" "$@" ) >"$log" 2>&1
    fi
}

# redub appends the platform folder to DUB_HOME (dub on Windows, .dub on POSIX).
dub_workspace()
{
    if [ "$WINDOWS" -eq 1 ]; then
        printf '%s\n' "$1/dub"
    else
        printf '%s\n' "$1/.dub"
    fi
}

have_dmd()
{
    if command -v dmd >/dev/null 2>&1; then return 0; fi
    if [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where dmd >nul 2>nul" >/dev/null 2>&1; then return 0; fi
    return 1
}

test_cache_custom_source_paths()
{
    local name="cachetest$SUFFIX"
    local d="$WORK/cache"
    local log="$WORK/cache.log"
    mkdir -p "$d/src" "$d/third_party"
    printf '%s\n' '{"name":"'"$name"'","sourcePaths":["src"],"importPaths":["third_party"],"targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'import std.stdio; void main(){writeln("v1");}' > "$d/src/main.d"
    printf '%s\n' 'module dummy;' > "$d/third_party/dummy.d"

    if ! redub_in "$d" 120 "$log" build --force; then
        fail cache_custom_source_paths "first build failed: $(detail "$log")"
        return
    fi

    local exe
    exe="$(artifact "$d" "$name")"
    if [ -z "$exe" ]; then
        fail cache_custom_source_paths "artifact not found"
        return
    fi
    chmod +x "$exe" 2>/dev/null || true
    local first
    first="$("$exe" 2>&1 | tr -d '\r')"
    if [ "$first" != "v1" ]; then
        fail cache_custom_source_paths "first build printed '$first', expected 'v1'"
        return
    fi

    printf '%s\n' 'import std.stdio; void main(){writeln("v2");}' > "$d/src/main.d"
    if ! redub_in "$d" 120 "$log" build; then
        fail cache_custom_source_paths "second build failed: $(detail "$log")"
        return
    fi

    local second
    second="$("$exe" 2>&1 | tr -d '\r')"
    if [ "$second" = "v2" ]; then
        pass cache_custom_source_paths
    else
        fail cache_custom_source_paths "edited source was ignored; binary still prints '$second' ($(detail "$log"))"
    fi
}

test_test_command_forwards_args()
{
    local name="testargs$SUFFIX"
    local d="$WORK/testargs"
    local log="$WORK/testargs.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    cat > "$d/source/app.d" <<'D'
import std.stdio;
void main(string[] args)
{
    foreach (a; args)
        if (a == "--filter=bar")
        {
            writeln("GOT_FILTER");
            return;
        }
    writeln("NO_FILTER");
}
D

    redub_in "$d" 120 "$log" test -- --filter=bar
    if grep -q 'GOT_FILTER' "$log"; then
        pass test_test_command_forwards_args
    else
        fail test_test_command_forwards_args "the test binary did not receive --filter=bar ($(detail "$log"))"
    fi
}

test_test_prefers_unittest_configuration()
{
    local name="utcfg$SUFFIX"
    local d="$WORK/utcfg"
    local log="$WORK/utcfg.log"
    local cfgs='"configurations":[{"name":"library","targetType":"library"},{"name":"unittest","versions":["UT_CFG"]},{"name":"other","versions":["OTHER_CFG"]}]'
    local dep='"dependencies":{"'"$name"'dep":{"path":"'
    local body='import std.stdio; unittest { version(UT_CFG) writeln("CFG_UNITTEST"); else version(OTHER_CFG) writeln("CFG_OTHER"); else writeln("CFG_DEFAULT"); }'
    mkdir -p "$d/source" "$d/inl" "$d/pth/source" "$d/dep/source" "$d/plain/source"
    printf '%s\n' '{"name":"'"$name"'",'"$dep"'dep"}},'"$cfgs"',"subPackages":[{"name":"inl","sourcePaths":["inl"],"importPaths":["inl"],'"$dep"'dep"}},'"$cfgs"'},"pth"]}' > "$d/dub.json"
    printf '%s\n' '{"name":"pth",'"$dep"'../dep"}},'"$cfgs"'}' > "$d/pth/dub.json"
    printf '%s\n' "module utroot; import utdep; $body" > "$d/source/utroot.d"
    printf '%s\n' "module utinl; import utdep; $body" > "$d/inl/utinl.d"
    printf '%s\n' "module utpth; import utdep; $body" > "$d/pth/source/utpth.d"
    # A dependency keeps the configuration a build gives it: its "unittest" one doesn't compile.
    printf '%s\n' '{"name":"'"$name"'dep","configurations":[{"name":"library","targetType":"library"},{"name":"unittest","versions":["DEP_UT"]}]}' > "$d/dep/dub.json"
    printf '%s\n' 'module utdep; version(DEP_UT) static assert(0, "DEP_GOT_UNITTEST");' > "$d/dep/source/utdep.d"
    printf '%s\n' '{"name":"'"$name"'plain","configurations":[{"name":"library","targetType":"library"},{"name":"other","versions":["OTHER_CFG"]}]}' > "$d/plain/dub.json"
    printf '%s\n' "module utplain; $body" > "$d/plain/source/utplain.d"

    local failures=""
    expect()
    {
        local dir=$1 want=$2
        shift 2
        redub_in "$dir" 120 "$log" test "$@"
        if ! grep -q "$want" "$log"; then
            failures="$failures [test $*: wanted $want, got $(detail "$log")]"
        fi
    }
    expect "$d" CFG_UNITTEST
    expect "$d" CFG_UNITTEST :inl
    expect "$d" CFG_UNITTEST :pth
    expect "$d" CFG_OTHER -c other
    expect "$d" CFG_OTHER :inl -c other
    expect "$d" CFG_OTHER :pth -c other
    expect "$d/plain" CFG_DEFAULT

    if [ -z "$failures" ]; then
        pass test_test_prefers_unittest_configuration
    else
        fail test_test_prefers_unittest_configuration "$failures"
    fi
}

test_config_platform_crash()
{
    local name="cfgtest$SUFFIX"
    local d="$WORK/config"
    local log="$WORK/config.log"
    local otherPlatform
    if [ "$WINDOWS" -eq 1 ]; then
        otherPlatform=osx
    elif [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
        otherPlatform=linux
    else
        otherPlatform=osx
    fi
    mkdir -p "$d/source"
    cat > "$d/dub.json" <<JSON
{"name":"$name","targetPath":"build","configurations":[
  {"name":"other","platforms":["$otherPlatform"],"sourcePaths":["source"]},
  {"name":"unittest","sourcePaths":["source"]}
]}
JSON
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --config other
    local status=$?
    if grep -qE 'ArrayIndexError|out of bounds' "$log"; then
        fail config_platform_crash "crashed instead of reporting an incompatible configuration ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        fail config_platform_crash "built a configuration that does not match the platform"
    else
        pass config_platform_crash
    fi
}

test_copy_files_no_match()
{
    local name="globtest$SUFFIX"
    local d="$WORK/glob"
    local log="$WORK/glob.log"
    mkdir -p "$d/source" "$d/assets"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","copyFiles":["assets/*.png"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf 'x' > "$d/assets/readme.txt"

    if [ "$HAVE_TIMEOUT" -eq 0 ]; then
        skip copy_files_no_match "timeout command not available"
        return
    fi

    redub_in "$d" 20 "$log" build
    local status=$?
    if [ "$status" -eq 124 ]; then
        fail copy_files_no_match "build hung when copyFiles glob matched no files"
    elif [ "$status" -eq 0 ]; then
        pass copy_files_no_match
    else
        fail copy_files_no_match "build failed with status $status ($(detail "$log"))"
    fi
}

test_unused_key_warning()
{
    local name="unusedtest$SUFFIX"
    local d="$WORK/unused"
    local log="$WORK/unused.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","sourcePath":["source"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force
    if grep -qiE 'unused keys|sourcePath' "$log"; then
        pass unused_key_warning
    else
        fail unused_key_warning "typo 'sourcePath' was silently ignored ($(detail "$log"))"
    fi
}

test_zip_slip()
{
    local out="$ROOT/build/zip_slip_test$EXE"
    local src="tests/regression/unit/zip_slip.d"
    local utils="package_suppliers/source/redub/libs/package_suppliers/utils.d"
    rm -f "$out"

    if command -v dmd >/dev/null 2>&1; then
        dmd -Ipackage_suppliers/source -of="$out" "$src" "$utils" >"$WORK/zip_build.log" 2>&1
    elif command -v ldc2 >/dev/null 2>&1; then
        ldc2 -I=package_suppliers/source -of="$out" "$src" "$utils" >"$WORK/zip_build.log" 2>&1
    elif [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where dmd >nul 2>nul" >/dev/null 2>&1; then
        cmd.exe /c "dmd -Ipackage_suppliers\\source -of=build\\zip_slip_test.exe tests\\regression\\unit\\zip_slip.d package_suppliers\\source\\redub\\libs\\package_suppliers\\utils.d" >"$WORK/zip_build.log" 2>&1
    else
        skip zip_slip "no D compiler found"
        return
    fi

    if [ ! -f "$out" ]; then
        fail zip_slip "could not compile the unit test: $(detail "$WORK/zip_build.log")"
        return
    fi

    chmod +x "$out" 2>/dev/null || true
    "$out" >"$WORK/zip_run.log" 2>&1
    if [ $? -eq 0 ]; then
        pass zip_slip
    else
        fail zip_slip "$(detail "$WORK/zip_run.log")"
    fi
}


test_root_only_dirty_uses_single_call()
{
    if ! command -v dmd >/dev/null 2>&1 && ! command -v ldc2 >/dev/null 2>&1; then
        skip root_only_dirty_uses_single_call "no D compiler found"
        return
    fi
    local name="rootsingle$SUFFIX"
    local depname="rootdep$SUFFIX"
    local d="$WORK/rootsingle"
    local log="$WORK/rootsingle.log"
    mkdir -p "$d/source" "$d/dep/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","dependencies":{"'"$depname"'":{"path":"dep"}}}' > "$d/dub.json"
    printf '%s\n' 'import '"$depname"'; void main(){foo();}' > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$depname"'","targetPath":"build"}' > "$d/dep/dub.json"
    printf '%s\n' 'module '"$depname"'; void foo(){}' > "$d/dep/source/$depname.d"

    if ! redub_in "$d" 120 "$WORK/rootsingle_first.log" build; then
        fail root_only_dirty_uses_single_call "setup build failed: $(detail "$WORK/rootsingle_first.log")"
        return
    fi
    printf '%s\n' 'import '"$depname"'; void main(){foo();} // changed' > "$d/source/app.d"
    if ! redub_in "$d" 120 "$log" build -v; then
        fail root_only_dirty_uses_single_call "incremental build failed: $(detail "$log")"
        return
    fi
    if grep -q 'Built+Linked:' "$log"; then
        pass root_only_dirty_uses_single_call
    else
        fail root_only_dirty_uses_single_call "root-only build did not use single-call ($(detail "$log"))"
    fi
}

test_static_library_incremental_parallel()
{
    local dc=dmd
    if ! have_dmd; then
        if command -v ldc2 >/dev/null 2>&1; then
            dc=ldc2
        else
            skip static_library_incremental_parallel "no D compiler found"
            return
        fi
    fi
    local name="libpar$SUFFIX"
    local d="$WORK/libpar"
    local log="$WORK/libpar.log"
    local lib="$d/build/$name.lib"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetType":"library","targetPath":"build","sourcePaths":["source"]}' > "$d/dub.json"
    printf '%s\n' 'module a; int answer(){return 1;}' > "$d/source/a.d"
    printf '%s\n' 'module b; import a; int twice(){return answer()*2;}' > "$d/source/b.d"
    printf '%s\n' 'module c; import b; int quad(){return twice()*2;}' > "$d/source/c.d"

    if ! redub_in "$d" 120 "$log" build --force --compiler="$dc" --build-strategy=incremental-parallel; then
        fail static_library_incremental_parallel "cold build failed: $(detail "$log")"
        return
    fi
    if [ -f "$d/build/lib$name.a" ]; then
        lib="$d/build/lib$name.a"
    fi
    if [ ! -s "$lib" ]; then
        fail static_library_incremental_parallel "library artifact not found ($(detail "$log"))"
        return
    fi
    if ! grep -q 'Built+Linked:' "$log"; then
        fail static_library_incremental_parallel "root library did not use the object build ($(detail "$log"))"
        return
    fi

    printf '%s\n' 'module a; int answer(){return 2;}' > "$d/source/a.d"
    if ! redub_in "$d" 120 "$log" build --compiler="$dc" --build-strategy=incremental-parallel; then
        fail static_library_incremental_parallel "incremental build failed: $(detail "$log")"
        return
    fi
    if [ ! -s "$lib" ]; then
        fail static_library_incremental_parallel "library artifact missing after rebuild: $(detail "$log")"
        return
    fi
    pass static_library_incremental_parallel
}

test_assume_compiler_version()
{
    local name="assumetest$SUFFIX"
    local d="$WORK/assume"
    local log="$WORK/assume.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    local dc assumption
    if command -v dmd >/dev/null 2>&1 || { [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where dmd >nul 2>nul" >/dev/null 2>&1; }; then
        dc=dmd
        assumption='dmd v[9.9.9] f[9.9.9]'
    elif command -v ldc2 >/dev/null 2>&1 || { [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where ldc2 >nul 2>nul" >/dev/null 2>&1; }; then
        dc=ldc2
        assumption='ldc2 v[9.9.9] f[9.9.9]'
    else
        skip assume_compiler_version "no D compiler found"
        return
    fi

    redub_in "$d" 120 "$log" build --force --compiler="$dc" --assume-compiler "$assumption" -v
    if grep -q '9\.9\.9' "$log"; then
        pass assume_compiler_version
    else
        fail assume_compiler_version "the assumed version was ignored ($(grep 'Resolved:' "$log" | head -1))"
    fi
}

test_single_file_without_name()
{
    local name="hello$SUFFIX"
    local d="$WORK/single"
    local log="$WORK/single.log"
    mkdir -p "$d"
    cat > "$d/$name.d" <<'D'
/+ dub.json:
{
    "targetPath": "build"
}
+/
import std.stdio;
void main() { writeln("single"); }
D

    redub_in "$d" 120 "$log" build --single "$name.d"
    local status=$?
    if [ "$status" -eq 0 ]; then
        pass single_file_without_name
    else
        fail single_file_without_name "single-file recipe without a name was rejected ($(detail "$log"))"
    fi
}

test_target_name_environment()
{
    local name="appname$SUFFIX"
    local target="myapp$SUFFIX"
    local d="$WORK/envname"
    local log="$WORK/envname.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetName":"'"$target"'","targetPath":"build","postBuildCommands":["echo DUB_TARGET_NAME=$DUB_TARGET_NAME"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force
    if grep -q "DUB_TARGET_NAME=$target" "$log"; then
        pass target_name_environment
    else
        fail target_name_environment "DUB_TARGET_NAME is not the targetName ($(grep 'DUB_TARGET_NAME' "$log" | head -1))"
    fi
}

test_environment_cycle()
{
    local name="envcycle$SUFFIX"
    local d="$WORK/envcycle"
    local log="$WORK/envcycle.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","environments":{"A":"$A"},"dflags":["-version=FOO$A"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    if [ "$HAVE_TIMEOUT" -eq 0 ]; then
        skip environment_cycle "timeout command not available"
        return
    fi

    redub_in "$d" 10 "$log" build
    local status=$?
    if [ "$status" -eq 124 ]; then
        fail environment_cycle "environment variable A=\$A made redub hang"
    else
        pass environment_cycle
    fi
}

test_posix_native_link_flags()
{
    local name="linktest$SUFFIX"
    local d="$WORK/link"
    local log="$WORK/link.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","language":"C","targetType":"executable","libs":["m"],"targetPath":"build"}' > "$d/dub.json"
    cat > "$d/source/main.c" <<'C'
#include <math.h>
int main(void) { return (int)sqrt(4.0) - 2; }
C

    if [ "$WINDOWS" -eq 1 ]; then
        skip posix_native_link_flags "Windows host; the bug is in the POSIX link command"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip posix_native_link_flags "gcc not found"
        return
    fi

    redub_in "$d" 120 "$log" build --force --c-compiler=gcc -v
    local status=$?
    if [ "$status" -ne 0 ]; then
        fail posix_native_link_flags "C build failed; inspect the link command ($(detail "$log"))"
    elif grep -q -- '-L-lm' "$log"; then
        fail posix_native_link_flags "link command used DMD's -L prefix in a native gcc link ($(grep -- '-L-lm' "$log" | head -1))"
    else
        pass posix_native_link_flags
    fi
}

test_parallel_environment()
{
    local name="parcheck$SUFFIX"
    local d="$WORK/parenv"
    local log="$WORK/parenv.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","postBuildCommands":["echo DUB_PARALLEL_BUILD=$DUB_PARALLEL_BUILD"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force
    if grep -q 'DUB_PARALLEL_BUILD=TRUE' "$log"; then
        pass parallel_environment
    else
        fail parallel_environment "DUB_PARALLEL_BUILD was not TRUE for an enabled parallel build ($(detail "$log"))"
    fi
}

test_platform_filter_typo()
{
    local name="cfgtpy$SUFFIX"
    local d="$WORK/cfgtypo"
    local log="$WORK/cfgtypo.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","configurations":[{"name":"typo","platforms":["window"],"sourcePaths":["source"]},{"name":"unittest","sourcePaths":["source"]}]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --config typo
    local status=$?
    if grep -qE 'ArrayIndexError|out of bounds' "$log"; then
        fail platform_filter_typo "crashed instead of reporting the incompatible configuration ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        fail platform_filter_typo "a typo in 'platforms' selected the configuration anyway"
    elif grep -qiE "incompatible|wasn't found" "$log"; then
        pass platform_filter_typo
    else
        fail platform_filter_typo "unexpected error: $(detail "$log")"
    fi
}

test_find_executable_skips_directory()
{
    local name="pathtest$SUFFIX"
    local d="$WORK/findexec"
    local log="$WORK/findexec.log"
    mkdir -p "$d/bin" "$d/proj/source"
    if [ "$WINDOWS" -eq 1 ]; then
        mkdir -p "$d/bin/dmd.exe"
    else
        mkdir -p "$d/bin/dmd"
    fi
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/proj/dub.json"
    printf '%s\n' 'void main(){}' > "$d/proj/source/app.d"

    ( cd "$d/proj" && PATH="$d/bin:$PATH" run_limited 120 "$REDUB" build --force ) >"$log" 2>&1
    if [ "$?" -eq 0 ]; then
        pass find_executable_skips_directory
    else
        fail find_executable_skips_directory "a directory named like the compiler broke PATH lookup ($(detail "$log"))"
    fi
}

test_compiler_semver_range()
{
    local name="compver$SUFFIX"
    local d="$WORK/compver"
    local log="$WORK/compver.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    local dc req
    if command -v dmd >/dev/null 2>&1 || { [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where dmd >nul 2>nul" >/dev/null 2>&1; }; then
        dc=dmd
        req='~>2.0'
    elif command -v ldc2 >/dev/null 2>&1 || { [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where ldc2 >nul 2>nul" >/dev/null 2>&1; }; then
        dc=ldc2
        req='~>1.0'
    else
        skip compiler_semver_range "no D compiler found"
        return
    fi

    redub_in "$d" 120 "$log" build --force --compiler="$dc@$req"
    if [ "$?" -eq 0 ]; then
        pass compiler_semver_range
    else
        fail compiler_semver_range "a semver range in --compiler was rejected ($(detail "$log"))"
    fi
}

test_root_target_name_environment()
{
    local name="rootname$SUFFIX"
    local target="myroot$SUFFIX"
    local d="$WORK/rootname"
    local log="$WORK/rootname.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetName":"'"$target"'","targetPath":"build","postBuildCommands":["echo DUB_ROOT_PACKAGE_TARGET_NAME=$DUB_ROOT_PACKAGE_TARGET_NAME"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force
    if grep -q "DUB_ROOT_PACKAGE_TARGET_NAME=$target" "$log"; then
        pass root_target_name_environment
    else
        fail root_target_name_environment "DUB_ROOT_PACKAGE_TARGET_NAME is not the root targetName ($(grep 'DUB_ROOT_PACKAGE_TARGET_NAME' "$log" | head -1))"
    fi
}

test_parallel_leaves_up_to_date()
{
    local name="leaves$SUFFIX"
    local d="$WORK/leaves"
    local log="$WORK/leaves.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    if ! redub_in "$d" 120 "$log" build --force; then
        fail parallel_leaves_up_to_date "setup build failed: $(detail "$log")"
        return
    fi

    redub_in "$d" 20 "$WORK/leaves2.log" build --parallel=leaves
    local status=$?
    if [ "$status" -eq 124 ]; then
        fail parallel_leaves_up_to_date "build hung on an up-to-date project with --parallel=leaves"
    elif [ "$status" -eq 0 ]; then
        pass parallel_leaves_up_to_date
    else
        fail parallel_leaves_up_to_date "exit $status with no useful output ($(detail "$WORK/leaves2.log"))"
    fi
}

test_meta_package_with_dependencies()
{
    local rootname="metaroot$SUFFIX"
    local metaname="meta$SUFFIX"
    local realname="real$SUFFIX"
    local d="$WORK/meta"
    local log="$WORK/meta.log"
    mkdir -p "$d/source" "$d/meta" "$d/real/source"
    printf '%s\n' '{"name":"'"$rootname"'","targetPath":"build","dependencies":{"'"$metaname"'":{"path":"meta"}}}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$metaname"'","targetType":"none","dependencies":{"'"$realname"'":{"path":"../real"}}}' > "$d/meta/dub.json"
    printf '%s\n' '{"name":"'"$realname"'","targetPath":"build"}' > "$d/real/dub.json"
    printf '%s\n' 'module '"$realname"'; void foo(){}' > "$d/real/source/$realname.d"

    redub_in "$d" 120 "$log" build --force
    local status=$?
    if grep -q "can't be independent when having dependencies" "$log"; then
        fail meta_package_with_dependencies "meta package with dependencies crashed the build ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        pass meta_package_with_dependencies
    else
        fail meta_package_with_dependencies "exit $status: $(detail "$log")"
    fi
}

test_missing_source_path()
{
    local rootname="missroot$SUFFIX"
    local depname="missdep$SUFFIX"
    local d="$WORK/missing"
    local log="$WORK/missing.log"
    mkdir -p "$d/source" "$d/dep"
    printf '%s\n' '{"name":"'"$rootname"'","targetPath":"build","dependencies":{"'"$depname"'":{"path":"dep"}}}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$depname"'","targetPath":"build","sourcePaths":["generated"]}' > "$d/dep/dub.json"

    redub_in "$d" 120 "$log" build --force
    local status=$?
    if grep -q "Internal Error" "$log"; then
        fail missing_source_path "missing sourcePaths produced an internal error ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        pass missing_source_path
    else
        fail missing_source_path "exit $status: $(detail "$log")"
    fi
}

test_breadth_empty_directory()
{
    local name="breadth$SUFFIX"
    local d="$WORK/breadth"
    local log="$WORK/breadth.log"
    mkdir -p "$d/source/empty"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force --breadth
    local status=$?
    if [ "$status" -eq 0 ]; then
        pass breadth_empty_directory
    else
        fail breadth_empty_directory "exit $status on a source tree with an empty subdirectory ($(detail "$log"))"
    fi
}

test_source_paths_prefix_collision()
{
    local name="prefix$SUFFIX"
    local d="$WORK/prefix"
    local log="$WORK/prefix.log"
    mkdir -p "$d/source" "$d/source_extra"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","sourcePaths":["source","source_extra"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf '%s\n' 'module extra; void extra(){}' > "$d/source_extra/extra.d"

    redub_in "$d" 120 "$log" build --force
    local exe
    exe="$(artifact "$d" "$name")"
    if [ -n "$exe" ]; then
        pass source_paths_prefix_collision
    else
        fail source_paths_prefix_collision "the valid 'source' directory was pruned by 'source_extra' ($(detail "$log"))"
    fi
}

test_amd64_platform_filter()
{
    local name="amd$SUFFIX"
    local d="$WORK/amd"
    local log="$WORK/amd.log"
    local arch
    arch="$(uname -m 2>/dev/null || true)"
    if [ "$arch" != "x86_64" ] && [ "$arch" != "amd64" ]; then
        skip amd64_platform_filter "host is not x86_64 ($arch)"
        return
    fi
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","configurations":[{"name":"amd","platforms":["amd64"],"sourcePaths":["source"]}]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force --config amd
    local status=$?
    if grep -q "No appropriate switch clause found for architecture" "$log"; then
        fail amd64_platform_filter "valid amd64 filter threw ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        pass amd64_platform_filter
    else
        fail amd64_platform_filter "exit $status: $(detail "$log")"
    fi
}

test_project_without_name()
{
    local d="$WORK/noname"
    local log="$WORK/noname.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    redub_in "$d" 120 "$log" build --force
    if grep -qi "must contain a 'name'" "$log"; then
        pass project_without_name
    else
        fail project_without_name "missing 'name' did not produce a clear error ($(detail "$log"))"
    fi
}

test_direct_c_lib_example()
{
    if ! command -v gcc >/dev/null 2>&1; then
        skip direct_c_lib_example "gcc not found"
        return
    fi
    local d="$WORK/directc"
    local log="$WORK/directc.log"
    cp -R "$ROOT/tests/direct_c_lib" "$d"

    redub_in "$d" 120 "$log" build --force --c-compiler=gcc
    if [ $? -ne 0 ]; then
        fail direct_c_lib_example "build failed ($(detail "$log"))"
        return
    fi
    local exe="$d/direct_c_lib$EXE"
    if [ ! -f "$exe" ]; then
        fail direct_c_lib_example "build succeeded but produced no artifact"
        return
    fi
    local out
    out="$("$exe" 2>&1)"
    if [ "$out" != "22" ]; then
        fail direct_c_lib_example "unexpected output '$out'"
    else
        pass direct_c_lib_example
    fi
}

test_external_target_commands()
{
    if [ "$WINDOWS" -eq 1 ]; then
        skip external_target_commands "requires a POSIX host"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip external_target_commands "gcc not found"
        return
    fi
    local name="external_cmd$SUFFIX"
    local d="$WORK/external_cmd"
    local log="$WORK/external_cmd.log"
    mkdir -p "$d/source" "$d/external"
    printf '%s\n' '{"name":"'"$name"'","targetType":"executable","language":"C","sourcePaths":["source"],"targetPath":"build","dependencies":{"external_cmd":{"path":"external"}}}' > "$d/dub.json"
    printf '%s\n' '#include <stdio.h>' 'int main(void){ puts("external ok"); return 0; }' > "$d/source/main.c"
    printf '%s\n' '{"name":"external_cmd","targetType":"external","preBuildCommands":["mkdir -p generated","printf pre > generated/pre.txt"],"postBuildCommands":["printf post > generated/post.txt"]}' > "$d/external/dub.json"

    if ! redub_in "$d" 120 "$log" build --force --parallel=no --c-compiler=gcc; then
        fail external_target_commands "build failed ($(detail "$log"))"
        return
    fi
    if [ ! -f "$d/external/generated/pre.txt" ]; then
        fail external_target_commands "preBuildCommands did not run"
        return
    fi
    if [ ! -f "$d/external/generated/post.txt" ]; then
        fail external_target_commands "postBuildCommands did not run"
        return
    fi
    if ! redub_in "$d/external" 120 "$WORK/external_root.log" build --force; then
        fail external_target_commands "external root build failed ($(detail "$WORK/external_root.log"))"
        return
    fi
    local exe out
    exe="$(artifact "$d" "$name")"
    if [ -z "$exe" ]; then
        fail external_target_commands "root artifact not found"
        return
    fi
    out="$("$exe" 2>&1)"
    if [ "$out" != "external ok" ]; then
        fail external_target_commands "unexpected output '$out'"
        return
    fi
    pass external_target_commands
}

ZLIB_TAG="v1.3.1"
ZLIB_CACHE="$ROOT/build/regression-cache/zlib-$ZLIB_TAG"

fetch_zlib()
{
    if [ -n "${ZLIB_SRC:-}" ]; then
        ZLIB_CACHE="$ZLIB_SRC"
    fi
    if [ -f "$ZLIB_CACHE/zlib.h" ] && [ -f "$ZLIB_CACHE/adler32.c" ]; then
        return 0
    fi
    [ -z "${ZLIB_SRC:-}" ] || return 1
    command -v git >/dev/null 2>&1 || return 1
    mkdir -p "$(dirname "$ZLIB_CACHE")"
    rm -rf "$ZLIB_CACHE" "$ZLIB_CACHE.tmp"
    if ! git clone --depth 1 --branch "$ZLIB_TAG" https://github.com/madler/zlib.git "$ZLIB_CACHE.tmp" >/dev/null 2>&1; then
        rm -rf "$ZLIB_CACHE.tmp"
        return 1
    fi
    mv "$ZLIB_CACHE.tmp" "$ZLIB_CACHE"
}

test_makefile_lib_zlib()
{
    if [ "$WINDOWS" -eq 1 ]; then
        skip makefile_lib_zlib "requires a POSIX host"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip makefile_lib_zlib "gcc not found"
        return
    fi
    if ! fetch_zlib; then
        skip makefile_lib_zlib "could not fetch zlib $ZLIB_TAG (network/git)"
        return
    fi
    if [ ! -f "$ZLIB_CACHE/Makefile" ] || [ ! -f "$ZLIB_CACHE/CMakeLists.txt" ]; then
        fail makefile_lib_zlib "zlib checkout is missing Makefile/CMakeLists.txt"
        return
    fi

    local pkg="$WORK/zlibpkg"
    local app="$WORK/zlibapp"
    local log="$WORK/zlib.log"
    mkdir -p "$pkg" "$app/source"

    local sources=""
    local f
    for f in adler32.c compress.c crc32.c deflate.c gzclose.c gzlib.c gzread.c gzwrite.c infback.c inffast.c inflate.c inftrees.c trees.c uncompr.c zutil.c; do
        if [ ! -f "$ZLIB_CACHE/$f" ]; then
            fail makefile_lib_zlib "missing zlib source $f"
            return
        fi
        sources="$sources${sources:+, }\"$ZLIB_CACHE/$f\""
    done

    cat > "$pkg/dub.json" <<EOF
{
	"name": "zlib",
	"targetType": "staticLibrary",
	"language": "C",
	"importPaths": ["$ZLIB_CACHE"],
	"versions": ["HAVE_UNISTD_H"],
	"sourceFiles": [$sources]
}
EOF

    cat > "$app/dub.json" <<'EOF'
{
	"name": "zlibapp",
	"targetType": "executable",
	"language": "C",
	"sourcePaths": ["source"],
	"dependencies": { "zlib": { "path": "../zlibpkg" } }
}
EOF

    cat > "$app/source/main.c" <<'EOF'
#include <zlib.h>
#include <stdio.h>
#include <string.h>

int main(void)
{
	const char *src = "hello hello hello";
	unsigned char packed[128], out[128];
	uLongf packedLen = sizeof(packed), outLen = sizeof(out);
	if(compress(packed, &packedLen, (const Bytef*)src, (uLong)strlen(src) + 1) != Z_OK)
		return 1;
	if(uncompress(out, &outLen, packed, packedLen) != Z_OK)
		return 2;
	printf("%s (%s)\n", (char*)out, zlibVersion());
	return 0;
}
EOF

    redub_in "$app" 180 "$log" build --force --c-compiler=gcc
    if [ $? -ne 0 ]; then
        fail makefile_lib_zlib "build failed ($(detail "$log"))"
        return
    fi
    if [ ! -f "$pkg/libzlib.a" ]; then
        fail makefile_lib_zlib "build succeeded but libzlib.a was not produced"
        return
    fi
    local out
    out="$("$app/zlibapp$EXE" 2>&1)"
    case "$out" in
        "hello hello hello"*) pass makefile_lib_zlib ;;
        *) fail makefile_lib_zlib "unexpected output '$out'" ;;
    esac
}

test_plugin_fetch_zlib()
{
    if [ "$WINDOWS" -eq 1 ]; then
        skip plugin_fetch_zlib "requires a POSIX host"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip plugin_fetch_zlib "gcc not found"
        return
    fi
    if ! fetch_zlib; then
        skip plugin_fetch_zlib "could not fetch zlib $ZLIB_TAG (network/git)"
        return
    fi

    local proj="$WORK/tests/fetch_zlib_plugin"
    local log="$WORK/plugin_zlib.log"
    mkdir -p "$WORK/tests"
    cp -R "$ROOT/tests/fetch_zlib_plugin" "$proj"

    ( cd "$proj" && export FETCHLIB_SRC="$ZLIB_CACHE" && run_limited 300 "$REDUB" build --force --c-compiler=gcc ) >"$log" 2>&1
    if [ $? -ne 0 ]; then
        fail plugin_fetch_zlib "build failed ($(detail "$log"))"
        return
    fi
    if [ ! -f "$proj/zlib/libzlib.a" ]; then
        fail plugin_fetch_zlib "build succeeded but the plugin did not produce libzlib.a"
        return
    fi
    local out
    out="$("$proj/fetch_zlib_plugin$EXE" 2>&1)"
    case "$out" in
        "hello hello hello"*) pass plugin_fetch_zlib ;;
        *) fail plugin_fetch_zlib "unexpected output '$out'" ;;
    esac
}

test_posix_c_dynamic_library()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip posix_c_dynamic_library "requires a Linux host"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip posix_c_dynamic_library "gcc not found"
        return
    fi
    local name="cdyn$SUFFIX"
    local d="$WORK/cdyn"
    local log="$WORK/cdyn.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","language":"C","targetType":"dynamicLibrary","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'int f(void){return 1;}' > "$d/source/f.c"

    redub_in "$d" 120 "$log" build --force --c-compiler=gcc
    local status=$?
    if [ "$status" -ne 0 ]; then
        fail posix_c_dynamic_library "gcc dynamic library build failed ($(detail "$log"))"
    elif [ -z "$(find "$d/build" -maxdepth 1 -name '*.so' -print -quit 2>/dev/null)" ]; then
        fail posix_c_dynamic_library "build succeeded but produced no .so"
    else
        pass posix_c_dynamic_library
    fi
}

test_dynamic_library_dependency()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip dynamic_library_dependency "requires a Linux host"
        return
    fi
    local dc=dmd
    if ! command -v dmd >/dev/null 2>&1; then
        if command -v ldc2 >/dev/null 2>&1; then
            dc=ldc2
        else
            skip dynamic_library_dependency "no D compiler found"
            return
        fi
    fi
    local name="dyndep$SUFFIX"
    local depname="dyndep_lib$SUFFIX"
    local d="$WORK/dyndep"
    local log="$WORK/dyndep.log"
    mkdir -p "$d/source" "$d/dep/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","dependencies":{"'"$depname"'":{"path":"dep"}}}' > "$d/dub.json"
    printf '%s\n' 'extern(C) int dep_value(); void main(){assert(dep_value()==42);}' > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$depname"'","targetType":"dynamicLibrary","targetPath":"build","sourcePaths":["source"]}' > "$d/dep/dub.json"
    printf '%s\n' 'export extern(C) int dep_value(){return 42;}' > "$d/dep/source/dep.d"

    if ! redub_in "$d" 120 "$log" build --force --compiler="$dc"; then
        fail dynamic_library_dependency "link against the shared library failed ($(detail "$log"))"
        return
    fi
    if [ -z "$(find "$d/dep/build" -maxdepth 1 -name '*.so' -print -quit 2>/dev/null)" ]; then
        fail dynamic_library_dependency "dependency produced no shared library"
        return
    fi
    pass dynamic_library_dependency
}

test_single_file_plugin_first_build()
{
    if ! command -v ldc2 >/dev/null 2>&1 && ! command -v dmd >/dev/null 2>&1; then
        skip single_file_plugin_first_build "no D compiler found"
        return
    fi
    local name="plugroot$SUFFIX"
    local plugin="plg$SUFFIX"
    local d="$WORK/plugfirst"
    local log="$WORK/plugfirst.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","plugins":{"'"$plugin"'":"'"$plugin"'.d"},"postGeneratePlugins":{"'"$plugin"'":["generated.txt"]}}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    cat > "$d/$plugin.d" <<EOF
module $plugin;
import redub.plugin.api;
class P : RedubPlugin
{
    extern(C) ref RedubPluginStatus preGenerate(RedubPluginData input, out RedubPluginData output, const ref string[] args, return ref RedubPluginStatus status)
    {
        return status = RedubPluginStatus.success();
    }
    extern(C) ref RedubPluginStatus postGenerate(RedubPluginData input, out RedubPluginData output, const ref string[] args, return ref RedubPluginStatus status)
    {
        import std.file;
        std.file.write(args[0], "ok");
        return status = RedubPluginStatus.success();
    }
    void postBuild() {}
}
mixin PluginEntrypoint!P;
EOF

    if ! redub_in "$d" 180 "$log" build; then
        fail single_file_plugin_first_build "first build failed ($(detail "$log"))"
        return
    fi
    if [ ! -f "$d/generated.txt" ]; then
        fail single_file_plugin_first_build "plugin did not run on the first build"
        return
    fi
    pass single_file_plugin_first_build
}

test_path_with_spaces()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip path_with_spaces "requires a Linux host"
        return
    fi
    if ! command -v gcc >/dev/null 2>&1; then
        skip path_with_spaces "gcc not found"
        return
    fi
    local name="spaces$SUFFIX"
    local d="$WORK/path with space"
    local log="$WORK/spaces.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","language":"C","targetType":"executable","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'int main(void){return 0;}' > "$d/source/main.c"

    redub_in "$d" 120 "$log" build --force --c-compiler=gcc
    if [ "$?" -eq 0 ]; then
        pass path_with_spaces
    else
        fail path_with_spaces "a project path containing spaces failed ($(detail "$log"))"
    fi
}

test_source_paths_nested()
{
    local name="nested$SUFFIX"
    local d="$WORK/nested"
    local log="$WORK/nested.log"
    mkdir -p "$d/source/sub"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build","sourcePaths":["source","source/sub"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf '%s\n' 'module sub; void sub(){}' > "$d/source/sub/sub.d"

    redub_in "$d" 120 "$log" build --force
    local exe
    exe="$(artifact "$d" "$name")"
    if [ -n "$exe" ] && ! grep -q "Path .*source was removed" "$log"; then
        pass source_paths_nested
    else
        fail source_paths_nested "the parent 'source' was removed instead of the nested 'source/sub' ($(detail "$log"))"
    fi
}

test_mini_regex_matches()
{
    local out="$ROOT/build/mini_regex_test$EXE"
    local src="tests/regression/unit/mini_regex.d"
    local impl="source/redub/misc/mini_regex.d"
    rm -f "$out"
    if command -v dmd >/dev/null 2>&1; then
        dmd -Isource -of="$out" "$src" "$impl" >"$WORK/mini_regex_build.log" 2>&1
    elif command -v ldc2 >/dev/null 2>&1; then
        ldc2 -I=source -of="$out" "$src" "$impl" >"$WORK/mini_regex_build.log" 2>&1
    elif [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where dmd >nul 2>nul" >/dev/null 2>&1; then
        cmd.exe /c "dmd -Isource -of=build\\mini_regex_test.exe tests\\regression\\unit\\mini_regex.d source\\redub\\misc\\mini_regex.d" >"$WORK/mini_regex_build.log" 2>&1
    else
        skip mini_regex_matches "no D compiler found"
        return
    fi
    if [ ! -f "$out" ]; then
        fail mini_regex_matches "could not compile unit test: $(detail "$WORK/mini_regex_build.log")"
        return
    fi
    chmod +x "$out" 2>/dev/null || true
    "$out" >"$WORK/mini_regex_run.log" 2>&1
    if [ "$?" -eq 0 ]; then
        pass mini_regex_matches
    else
        fail mini_regex_matches "$(detail "$WORK/mini_regex_run.log")"
    fi
}

test_compiler_detection_cc()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip compiler_detection_cc "requires a Linux host"
        return
    fi
    if ! command -v cc >/dev/null 2>&1; then
        skip compiler_detection_cc "cc not found"
        return
    fi
    local name="ccdetect$SUFFIX"
    local d="$WORK/ccdetect"
    local log="$WORK/ccdetect.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","language":"C","targetType":"executable","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'int main(void){return 0;}' > "$d/source/main.c"

    redub_in "$d" 120 "$log" build --force --c-compiler=cc
    if [ "$?" -eq 0 ]; then
        pass compiler_detection_cc
    else
        fail compiler_detection_cc "a valid 'cc' compiler was rejected ($(detail "$log"))"
    fi
}

test_dependency_upgrade_deep_diamond()
{
    local rootname="diamondroot$SUFFIX"
    local d="$WORK/diamond"
    local log="$WORK/diamond.log"
    local workspace
    workspace="$(dub_workspace "$d/home")"
    mkdir -p "$workspace/packages" "$d/root/source" "$d/A/source" "$d/B/source" "$d/C/source" \
        "$d/x10/source" "$d/x12/source" "$d/olddep/source" "$d/newdep/source"

    printf '%s\n' '{"name":"'"$rootname"'","targetPath":"build","dependencies":{"dia":{"path":"../A"},"dib":{"path":"../B"}}}' > "$d/root/dub.json"
    printf '%s\n' 'void main(){}' > "$d/root/source/app.d"

    printf '%s\n' '{"name":"dia","targetPath":"build","dependencies":{"diamondx":"~>1.0"}}' > "$d/A/dub.json"
    printf '%s\n' 'module dia; void a(){}' > "$d/A/source/dia.d"
    printf '%s\n' '{"name":"dib","targetPath":"build","dependencies":{"dic":{"path":"../C"}}}' > "$d/B/dub.json"
    printf '%s\n' 'module dib; void b(){}' > "$d/B/source/dib.d"
    printf '%s\n' '{"name":"dic","targetPath":"build","dependencies":{"diamondx":"~>1.2"}}' > "$d/C/dub.json"
    printf '%s\n' 'module dic; void c(){}' > "$d/C/source/dic.d"

    printf '%s\n' '{"name":"diamondx","version":"1.0.0","targetPath":"build","dependencies":{"olddep":{"path":"../olddep"}}}' > "$d/x10/dub.json"
    printf '%s\n' 'module diamondx; void x(){}' > "$d/x10/source/diamondx.d"
    printf '%s\n' '{"name":"diamondx","version":"1.2.0","targetPath":"build","dependencies":{"newdep":{"path":"../newdep"}}}' > "$d/x12/dub.json"
    printf '%s\n' 'module diamondx; import newdep; void x(){ newdep.foo(); }' > "$d/x12/source/diamondx.d"
    printf '%s\n' '{"name":"olddep","targetPath":"build"}' > "$d/olddep/dub.json"
    printf '%s\n' 'module olddep; void foo(){}' > "$d/olddep/source/olddep.d"
    printf '%s\n' '{"name":"newdep","targetPath":"build"}' > "$d/newdep/dub.json"
    printf '%s\n' 'module newdep; void foo(){}' > "$d/newdep/source/newdep.d"

    local x10 x12
    if [ "$WINDOWS" -eq 1 ]; then
        x10="$(winpath "$d/x10" | sed 's/\\/\\\\/g')"
        x12="$(winpath "$d/x12" | sed 's/\\/\\\\/g')"
    else
        x10="$d/x10"
        x12="$d/x12"
    fi
    printf '%s\n' '[{"name":"diamondx","version":"1.0.0","path":"'"$x10"'"},{"name":"diamondx","version":"1.2.0","path":"'"$x12"'"}]' > "$workspace/packages/local-packages.json"

    redub_with_dub_home "$d/root" "$d/home" "$log" build --force
    if [ "$?" -eq 0 ]; then
        pass dependency_upgrade_deep_diamond
    else
        fail dependency_upgrade_deep_diamond "upgraded dependency did not bring its new children ($(detail "$log"))"
    fi
}

test_ldc_cache_with_space()
{
    local name="ldcspace$SUFFIX"
    local d="$WORK/ldcspace"
    local log="$WORK/ldcspace.log"
    if command -v ldc2 >/dev/null 2>&1 || { [ "$WINDOWS" -eq 1 ] && cmd.exe /c "where ldc2 >nul 2>nul" >/dev/null 2>&1; }; then
        :
    else
        skip ldc_cache_with_space "ldc2 not found"
        return
    fi
    mkdir -p "$d/root/source" "$d/home with space/dub"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/root/dub.json"
    printf '%s\n' 'void main(){}' > "$d/root/source/app.d"

    redub_with_dub_home "$d/root" "$d/home with space" "$log" build --force --compiler=ldc2
    if [ "$?" -eq 0 ]; then
        pass ldc_cache_with_space
    else
        fail ldc_cache_with_space "LDC build failed when DUB_HOME contains a space ($(detail "$log"))"
    fi
}

test_clang_multiple_sources()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip clang_multiple_sources "requires a Linux host"
        return
    fi
    if ! command -v clang >/dev/null 2>&1; then
        skip clang_multiple_sources "clang not found"
        return
    fi
    local name="clangmulti$SUFFIX"
    local d="$WORK/clangmulti"
    local log="$WORK/clangmulti.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","language":"C","targetType":"executable","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'int a(void){return 1;}' > "$d/source/a.c"
    printf '%s\n' 'int main(void){return 0;}' > "$d/source/main.c"

    redub_in "$d" 120 "$log" build --force --c-compiler=clang
    if [ "$?" -eq 0 ]; then
        pass clang_multiple_sources
    else
        fail clang_multiple_sources "clang with multiple sources failed ($(detail "$log"))"
    fi
}

test_make_file_executable()
{
    if [ "$WINDOWS" -eq 1 ] || [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        skip make_file_executable "requires a Linux host"
        return
    fi
    local out="$ROOT/build/make_file_executable_test"
    local src="tests/regression/unit/make_file_executable.d"
    local impl="source/redub/misc/make_file_executable.d"
    rm -f "$out"
    if command -v dmd >/dev/null 2>&1; then
        dmd -Isource -of="$out" "$src" "$impl" >"$WORK/make_exec_build.log" 2>&1
    elif command -v ldc2 >/dev/null 2>&1; then
        ldc2 -I=source -of="$out" "$src" "$impl" >"$WORK/make_exec_build.log" 2>&1
    else
        skip make_file_executable "no D compiler found"
        return
    fi
    if [ ! -f "$out" ]; then
        fail make_file_executable "could not compile unit test: $(detail "$WORK/make_exec_build.log")"
        return
    fi
    chmod +x "$out" 2>/dev/null || true
    "$out" >"$WORK/make_exec_run.log" 2>&1
    if [ "$?" -eq 0 ]; then
        pass make_file_executable
    else
        fail make_file_executable "$(detail "$WORK/make_exec_run.log")"
    fi
}

test_subpackage_root_path_cache()
{
    local name="subpkgcache$SUFFIX"
    local d="$WORK/subpkgcache"
    local log="$WORK/subpkgcache.log"
    mkdir -p "$d/source" "$d/modules/nir/source"
    cat > "$d/dub.json" <<JSON
{
  "name": "$name",
  "targetPath": "build",
  "subPackages": ["modules/nir"],
  "dependencies": {
    "$name:nir": {"path": "."}
  }
}
JSON
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    printf '%s\n' '{"name":"nir","targetPath":"build","sourcePaths":["source"]}' > "$d/modules/nir/dub.json"
    printf '%s\n' 'module nir; void f(){}' > "$d/modules/nir/source/nir.d"

    redub_in "$d" 120 "$log" build --force
    local status=$?
    if grep -q "was requested from path" "$log"; then
        fail subpackage_root_path_cache "subpackage cached from its own directory was rejected when resolved from the root ($(detail "$log"))"
    elif [ "$status" -eq 0 ]; then
        pass subpackage_root_path_cache
    else
        fail subpackage_root_path_cache "exit $status: $(detail "$log")"
    fi
}

test_failed_build_keeps_cache()
{
    local rootname="failroot$SUFFIX"
    local depname="faildep$SUFFIX"
    local d="$WORK/failcache"
    local log="$WORK/failcache.log"
    mkdir -p "$d/source" "$d/dep/source"

    local dc
    if command -v dmd >/dev/null 2>&1; then
        dc=dmd
    elif command -v ldc2 >/dev/null 2>&1; then
        dc=ldc2
    else
        skip failed_build_keeps_cache "no D compiler found"
        return
    fi

    printf '%s\n' '{"name":"'"$rootname"'","targetPath":"build","dependencies":{"'"$depname"'":{"path":"dep"}}}' > "$d/dub.json"
    {
        printf '%s\n' 'module app;'
        printf '%s\n' 'import '"$depname"';'
        printf '%s\n' 'extern(C) void redub_missing_symbol();'
        printf '%s\n' 'void main(){ foo(); redub_missing_symbol(); }'
    } > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$depname"'","targetPath":"build"}' > "$d/dep/dub.json"
    printf '%s\n' 'module '"$depname"'; void foo(){}' > "$d/dep/source/$depname.d"

    if redub_in "$d" 120 "$log" build --compiler="$dc"; then
        fail failed_build_keeps_cache "a link error was not reported"
        return
    fi

    redub_in "$d" 120 "$log" build --compiler="$dc"
    if grep -q "Will Build:.*$depname" "$log"; then
        fail failed_build_keeps_cache "the already compiled dependency was rebuilt after a failed build ($(detail "$log"))"
    elif grep -qE "Up-to-Date:.*$depname|Copy Enough:.*$depname" "$log"; then
        pass failed_build_keeps_cache
    else
        fail failed_build_keeps_cache "dependency was neither up-to-date nor rebuilt ($(detail "$log"))"
    fi
}

test_excluded_dependency_file_does_not_invalidate()
{
    local rootname="exclroot$SUFFIX"
    local depname="excldep$SUFFIX"
    local d="$WORK/excluded"
    local log="$WORK/excluded.log"
    mkdir -p "$d/source" "$d/dep/source"

    local dc
    if command -v dmd >/dev/null 2>&1; then
        dc=dmd
    elif command -v ldc2 >/dev/null 2>&1; then
        dc=ldc2
    else
        skip excluded_dependency_file "no D compiler found"
        return
    fi

    printf '%s\n' '{"name":"'"$rootname"'","targetPath":"build","dependencies":{"'"$depname"'":{"path":"dep"}}}' > "$d/dub.json"
    printf '%s\n' 'import '"$depname"'; void main(){ foo(); }' > "$d/source/app.d"
    printf '%s\n' '{"name":"'"$depname"'","targetPath":"build","excludedSourceFiles":["source/ignored.d"]}' > "$d/dep/dub.json"
    printf '%s\n' 'module '"$depname"'; void foo(){}' > "$d/dep/source/$depname.d"
    printf '%s\n' 'module ignored; void unused(){}' > "$d/dep/source/ignored.d"

    if ! redub_in "$d" 120 "$log" build --force --compiler="$dc"; then
        fail excluded_dependency_file "setup build failed: $(detail "$log")"
        return
    fi

    sleep 1
    printf '%s\n' 'module ignored; void unused(){ int changed = 42; }' > "$d/dep/source/ignored.d"

    redub_in "$d" 120 "$log" build --compiler="$dc"
    if grep -q "Built:" "$log"; then
        fail excluded_dependency_file "changing an excluded dependency file triggered a rebuild ($(detail "$log"))"
    elif grep -q "skipping linking" "$log"; then
        pass excluded_dependency_file
    else
        fail excluded_dependency_file "expected an up-to-date build ($(detail "$log"))"
    fi
}

test_copy_failure_keeps_cache()
{
    if [ "$WINDOWS" -eq 1 ]; then
        skip copy_failure_keeps_cache "needs POSIX directory permissions"
        return
    fi
    local name="copyfail$SUFFIX"
    local d="$WORK/copyfail"
    local log="$WORK/copyfail.log"
    mkdir -p "$d/source" "$d/out"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"out"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"

    chmod a-w "$d/out"
    if touch "$d/out/.probe" 2>/dev/null; then
        rm -f "$d/out/.probe"
        chmod u+w "$d/out"
        skip copy_failure_keeps_cache "cannot make the output unwritable (running as root?)"
        return
    fi

    # 1) The artifact cannot be delivered, so the build must fail.
    if redub_in "$d" 120 "$log" build; then
        chmod u+w "$d/out"
        fail copy_failure_keeps_cache "build reported success despite an unwritable output ($(detail "$log"))"
        return
    fi
    if [ -e "$d/out/$name" ] || [ -e "$d/out/$name.exe" ]; then
        chmod u+w "$d/out"
        fail copy_failure_keeps_cache "an artifact exists even though the output is unwritable"
        return
    fi

    # 2) The compilation was cached, so a retry must not rebuild.
    redub_in "$d" 120 "$log" build
    if grep -qE "Built:|Built\+Linked:|Will Build:" "$log"; then
        chmod u+w "$d/out"
        fail copy_failure_keeps_cache "the failed copy discarded the compilation cache ($(detail "$log"))"
        return
    fi

    # 3) Once the destination is writable, it is delivered from the cache.
    chmod u+w "$d/out"
    if ! redub_in "$d" 120 "$log" build; then
        fail copy_failure_keeps_cache "build still failed after the output became writable ($(detail "$log"))"
        return
    fi
    if grep -qE "Built:|Built\+Linked:" "$log"; then
        fail copy_failure_keeps_cache "the artifact was rebuilt instead of copied from the cache ($(detail "$log"))"
        return
    fi
    if [ ! -e "$d/out/$name" ] && [ ! -e "$d/out/$name.exe" ]; then
        fail copy_failure_keeps_cache "the artifact was not delivered after the output became writable"
        return
    fi
    pass copy_failure_keeps_cache
}

make_shared_cache_dep()
{
    local base=$1
    mkdir -p "$base/deps/mylib/source"
    printf '%s\n' '{"name":"mylib","targetType":"library","sourcePaths":["source"]}' > "$base/deps/mylib/dub.json"
    printf '%s\n' 'module mylib; int answer(){ return 42; }' > "$base/deps/mylib/source/mylib.d"
}

make_shared_cache_project()
{
    local base=$1
    local proj=$2
    local name=$3
    local version=${4:-}
    mkdir -p "$base/$proj/source"
    if [ -n "$version" ]; then
        printf '%s\n' '{"name":"'"$name"'","targetType":"executable","sourcePaths":["source"],"versions":["'"$version"'"],"dependencies":{"mylib":{"path":"../deps/mylib"}}}' > "$base/$proj/dub.json"
    else
        printf '%s\n' '{"name":"'"$name"'","targetType":"executable","sourcePaths":["source"],"dependencies":{"mylib":{"path":"../deps/mylib"}}}' > "$base/$proj/dub.json"
    fi
    printf '%s\n' 'import mylib; void main(){ auto x = answer(); }' > "$base/$proj/source/app.d"
}

test_shared_dependency_cache()
{
    if ! have_dmd; then skip shared_dependency_cache "no D compiler found"; return; fi
    local base="$WORK/shareddep"
    local home="$WORK/shareddep_home"
    local p1log="$WORK/shareddep_p1.log"
    local p2log="$WORK/shareddep_p2.log"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1
    make_shared_cache_project "$base" p2 p2

    if ! redub_with_dub_home "$base/p1" "$home" "$p1log" build; then
        fail shared_dependency_cache "p1 build failed: $(detail "$p1log")"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build; then
        fail shared_dependency_cache "p2 build failed: $(detail "$p2log")"
        return
    fi
    if grep -q "Built: mylib" "$p1log" && grep -q "Up-to-Date: mylib" "$p2log"; then
        pass shared_dependency_cache
    else
        fail shared_dependency_cache "p2 did not reuse mylib (p2: $(detail "$p2log"))"
    fi
}

test_shared_dependency_cache_change()
{
    if ! have_dmd; then skip shared_dependency_cache_change "no D compiler found"; return; fi
    local base="$WORK/shareddep_change"
    local home="$WORK/shareddep_change_home"
    local p1log="$WORK/shareddep_change_p1.log"
    local p2log="$WORK/shareddep_change_p2.log"
    local p1againlog="$WORK/shareddep_change_p1_again.log"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1
    make_shared_cache_project "$base" p2 p2

    if ! redub_with_dub_home "$base/p1" "$home" "$p1log" build; then
        fail shared_dependency_cache_change "p1 build failed: $(detail "$p1log")"
        return
    fi
    sleep 1
    printf '%s\n' 'module mylib; int answer(){ return 42; } int answer2(){ return 43; }' > "$base/deps/mylib/source/mylib.d"
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build; then
        fail shared_dependency_cache_change "p2 build failed: $(detail "$p2log")"
        return
    fi
    if ! grep -q "Built: mylib" "$p2log"; then
        fail shared_dependency_cache_change "p2 did not rebuild changed mylib (p2: $(detail "$p2log"))"
        return
    fi
    if ! redub_with_dub_home "$base/p1" "$home" "$p1againlog" build; then
        fail shared_dependency_cache_change "p1 rebuild failed: $(detail "$p1againlog")"
        return
    fi
    if grep -q "Up-to-Date: mylib" "$p1againlog"; then
        pass shared_dependency_cache_change
    else
        fail shared_dependency_cache_change "p1 did not reuse mylib rebuilt by p2 (p1: $(detail "$p1againlog"))"
    fi
}

test_shared_dependency_cache_version_flags()
{
    if ! have_dmd; then skip shared_dependency_cache_version_flags "no D compiler found"; return; fi
    local base="$WORK/shareddep_flags"
    local home="$WORK/shareddep_flags_home"
    local p1log="$WORK/shareddep_flags_p1.log"
    local p2log="$WORK/shareddep_flags_p2.log"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1 P1_FLAG
    make_shared_cache_project "$base" p2 p2 P2_FLAG

    if ! redub_with_dub_home "$base/p1" "$home" "$p1log" build; then
        fail shared_dependency_cache_version_flags "p1 build failed: $(detail "$p1log")"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build; then
        fail shared_dependency_cache_version_flags "p2 build failed: $(detail "$p2log")"
        return
    fi
    if grep -q "Built: mylib" "$p2log" && ! grep -q "Up-to-Date: mylib" "$p2log"; then
        pass shared_dependency_cache_version_flags
    else
        fail shared_dependency_cache_version_flags "p2 reused mylib across different version flags (p2: $(detail "$p2log"))"
    fi
}

test_shared_dependency_cache_force()
{
    if ! have_dmd; then skip shared_dependency_cache_force "no D compiler found"; return; fi
    local base="$WORK/shareddep_force"
    local home="$WORK/shareddep_force_home"
    local p1log="$WORK/shareddep_force_p1.log"
    local p2log="$WORK/shareddep_force_p2.log"
    local p1forcelog="$WORK/shareddep_force_p1_force.log"
    local p2againlog="$WORK/shareddep_force_p2_again.log"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1
    make_shared_cache_project "$base" p2 p2

    if ! redub_with_dub_home "$base/p1" "$home" "$p1log" build; then
        fail shared_dependency_cache_force "p1 build failed: $(detail "$p1log")"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build; then
        fail shared_dependency_cache_force "p2 build failed: $(detail "$p2log")"
        return
    fi
    if ! redub_with_dub_home "$base/p1" "$home" "$p1forcelog" build --force; then
        fail shared_dependency_cache_force "p1 forced build failed: $(detail "$p1forcelog")"
        return
    fi
    if ! grep -q "Built: mylib" "$p1forcelog"; then
        fail shared_dependency_cache_force "forced build did not rebuild mylib (p1: $(detail "$p1forcelog"))"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2againlog" build; then
        fail shared_dependency_cache_force "p2 build after force failed: $(detail "$p2againlog")"
        return
    fi
    if grep -q "Built: mylib" "$p2againlog"; then
        fail shared_dependency_cache_force "p2 rebuilt mylib after p1 forced it (p2: $(detail "$p2againlog"))"
    else
        pass shared_dependency_cache_force
    fi
}

test_shared_dependency_cache_parallel_modes()
{
    if ! have_dmd; then skip shared_dependency_cache_parallel_modes "no D compiler found"; return; fi
    local base="$WORK/shareddep_parallel"
    local home="$WORK/shareddep_parallel_home"
    local p1log="$WORK/shareddep_parallel_p1.log"
    local p2log="$WORK/shareddep_parallel_p2.log"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1
    make_shared_cache_project "$base" p2 p2

    if ! redub_with_dub_home "$base/p1" "$home" "$p1log" build --parallel=no; then
        fail shared_dependency_cache_parallel_modes "p1 build failed: $(detail "$p1log")"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build --parallel=leaves; then
        fail shared_dependency_cache_parallel_modes "p2 build failed: $(detail "$p2log")"
        return
    fi
    if grep -q "Up-to-Date: mylib" "$p2log"; then
        pass shared_dependency_cache_parallel_modes
    else
        fail shared_dependency_cache_parallel_modes "p2 did not reuse mylib (p2: $(detail "$p2log"))"
    fi
}

test_clean_all()
{
    if ! have_dmd; then skip clean_all "no D compiler found"; return; fi
    local base="$WORK/cleanall"
    local home="$WORK/cleanall_home"
    local buildlog="$WORK/cleanall_build.log"
    local cleanlog="$WORK/cleanall_clean.log"
    local rebuildlog="$WORK/cleanall_rebuild.log"
    local workspace
    workspace="$(dub_workspace "$home")"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1

    if ! redub_with_dub_home "$base/p1" "$home" "$buildlog" build; then
        fail clean_all "setup build failed: $(detail "$buildlog")"
        return
    fi
    if [ ! -d "$workspace/.redub" ]; then
        fail clean_all "cache folder was not created"
        return
    fi
    if ! redub_with_dub_home "$base/p1" "$home" "$cleanlog" clean --all; then
        fail clean_all "clean --all failed: $(detail "$cleanlog")"
        return
    fi
    if [ -e "$workspace/.redub" ]; then
        fail clean_all "clean --all left the cache folder behind"
        return
    fi
    if ! redub_with_dub_home "$base/p1" "$home" "$rebuildlog" build; then
        fail clean_all "rebuild failed: $(detail "$rebuildlog")"
        return
    fi
    if grep -q "Built: mylib" "$rebuildlog"; then
        pass clean_all
    else
        fail clean_all "rebuild did not recreate mylib (log: $(detail "$rebuildlog"))"
    fi
}

test_clean_orphan_tmp()
{
    if ! have_dmd; then skip clean_orphan_tmp "no D compiler found"; return; fi
    local base="$WORK/cleantmp"
    local home="$WORK/cleantmp_home"
    local buildlog="$WORK/cleantmp_build.log"
    local cleanlog="$WORK/cleantmp_clean.log"
    local p2log="$WORK/cleantmp_p2.log"
    local workspace
    workspace="$(dub_workspace "$home")"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1
    make_shared_cache_project "$base" p2 p2

    if ! redub_with_dub_home "$base/p1" "$home" "$buildlog" build; then
        fail clean_orphan_tmp "setup build failed: $(detail "$buildlog")"
        return
    fi
    printf 'orphan' > "$workspace/.redub/orphan.tmp"
    if ! redub_with_dub_home "$base/p1" "$home" "$cleanlog" clean; then
        fail clean_orphan_tmp "clean failed: $(detail "$cleanlog")"
        return
    fi
    if [ -e "$workspace/.redub/orphan.tmp" ]; then
        fail clean_orphan_tmp "clean left orphan .tmp behind"
        return
    fi
    if [ "$(find "$workspace/.redub" -maxdepth 1 -name '*.bin' 2>/dev/null | wc -l)" -lt 1 ]; then
        fail clean_orphan_tmp "clean removed the shared dependency cache"
        return
    fi
    if ! redub_with_dub_home "$base/p2" "$home" "$p2log" build; then
        fail clean_orphan_tmp "p2 build failed: $(detail "$p2log")"
        return
    fi
    if grep -q "Built: mylib" "$p2log"; then
        fail clean_orphan_tmp "p2 recompiled mylib instead of reusing the kept cache (p2: $(detail "$p2log"))"
    elif grep -q "Up-to-Date: mylib" "$p2log" || grep -q "Copy Enough: mylib" "$p2log"; then
        pass clean_orphan_tmp
    else
        fail clean_orphan_tmp "p2 did not reuse the kept dependency cache (p2: $(detail "$p2log"))"
    fi
}

test_clean_old_cache()
{
    if ! have_dmd; then skip clean_old_cache "no D compiler found"; return; fi
    local base="$WORK/cleanold"
    local home="$WORK/cleanold_home"
    local buildlog="$WORK/cleanold_build.log"
    local cleanlog="$WORK/cleanold_clean.log"
    local workspace
    workspace="$(dub_workspace "$home")"
    make_shared_cache_dep "$base"
    make_shared_cache_project "$base" p1 p1

    if ! redub_with_dub_home "$base/p1" "$home" "$buildlog" build; then
        fail clean_old_cache "setup build failed: $(detail "$buildlog")"
        return
    fi
    touch -d '40 days ago' "$workspace/.redub"/*.bin
    if ! redub_with_dub_home "$base/p1" "$home" "$cleanlog" clean; then
        fail clean_old_cache "clean failed: $(detail "$cleanlog")"
        return
    fi
    if [ "$(find "$workspace/.redub" -maxdepth 1 -name '*.bin' 2>/dev/null | wc -l)" -eq 0 ]; then
        pass clean_old_cache
    else
        fail clean_old_cache "clean did not remove old cache entries"
    fi
}

test_single_call_output_is_executable()
{
    if [ "$WINDOWS" -eq 1 ]; then
        skip single_call_output_is_executable "posix-only executable bit check"
        return
    fi
    if ! command -v dmd >/dev/null 2>&1 && ! command -v ldc2 >/dev/null 2>&1; then
        skip single_call_output_is_executable "no D compiler found"
        return
    fi
    local name="execbits$SUFFIX"
    local d="$WORK/execbits"
    local log="$WORK/execbits.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    if ! redub_in "$d" 120 "$log" build; then
        fail single_call_output_is_executable "build failed: $(detail "$log")"
        return
    fi
    local exe
    exe="$(artifact "$d" "$name")"
    if [ -z "$exe" ]; then
        fail single_call_output_is_executable "artifact not found"
    elif [ ! -x "$exe" ]; then
        fail single_call_output_is_executable "output '$exe' is not executable"
    else
        pass single_call_output_is_executable
    fi
}

test_icon_resource_not_in_project()
{
    if [ "$WINDOWS" -eq 0 ]; then
        skip icon_resource_not_in_project "requires a Windows host"
        return
    fi
    if [ ! -f "$ROOT/logo16.png" ]; then
        skip icon_resource_not_in_project "icon fixture missing"
        return
    fi
    local name="icontest$SUFFIX"
    local d="$WORK/icon"
    local log="$WORK/icon.log"
    mkdir -p "$d/source"
    cp "$ROOT/logo16.png" "$d/icon.png"
    printf '%s\n' '{"name":"'"$name"'","targetType":"executable","targetPath":"build","icon":["icon.png"]}' > "$d/dub.json"
    printf '%s\n' 'void main(){}' > "$d/source/app.d"
    if ! redub_in "$d" 120 "$log" build --force; then
        fail icon_resource_not_in_project "build failed: $(detail "$log")"
        return
    fi
    if [ -z "$(artifact "$d" "$name")" ]; then
        fail icon_resource_not_in_project "artifact not found"
        return
    fi
    local res
    res="$(find "$d" -maxdepth 1 -name '*.res' -print -quit 2>/dev/null)"
    if [ -n "$res" ]; then
        fail icon_resource_not_in_project "resource written into the project: $res"
    else
        pass icon_resource_not_in_project
    fi
}

test_root_library_keeps_app_d()
{
    if ! have_dmd; then
        skip root_library_keeps_app_d "no D compiler found"
        return
    fi
    local name="rootlib$SUFFIX"
    local d="$WORK/rootlib"
    local log="$WORK/rootlib.log"
    mkdir -p "$d/source"
    printf '%s\n' '{"name":"'"$name"'","targetType":"staticLibrary","targetPath":"build"}' > "$d/dub.json"
    printf '%s\n' 'module app; int f(){ return 1; }' > "$d/source/app.d"
    if ! redub_in "$d" 120 "$log" build --force; then
        fail root_library_keeps_app_d "build failed: $(detail "$log")"
        return
    fi
    if [ -n "$(find "$d/build" -maxdepth 1 \( -name "$name.lib" -o -name "lib$name.a" \) -print -quit 2>/dev/null)" ]; then
        pass root_library_keeps_app_d
    else
        fail root_library_keeps_app_d "library artifact not found"
    fi
}

test_cache_custom_source_paths
test_single_call_output_is_executable
test_icon_resource_not_in_project
test_root_library_keeps_app_d
test_shared_dependency_cache
test_shared_dependency_cache_change
test_shared_dependency_cache_version_flags
test_shared_dependency_cache_force
test_shared_dependency_cache_parallel_modes
test_clean_all
test_clean_orphan_tmp
test_clean_old_cache
test_failed_build_keeps_cache
test_copy_failure_keeps_cache
test_excluded_dependency_file_does_not_invalidate
test_test_command_forwards_args
test_test_prefers_unittest_configuration
test_config_platform_crash
test_copy_files_no_match
test_unused_key_warning
test_zip_slip
test_root_only_dirty_uses_single_call
test_static_library_incremental_parallel
test_assume_compiler_version
test_parallel_environment
test_platform_filter_typo
test_find_executable_skips_directory
test_compiler_semver_range
test_posix_native_link_flags
test_single_file_without_name
test_target_name_environment
test_root_target_name_environment
test_environment_cycle
test_parallel_leaves_up_to_date
test_meta_package_with_dependencies
test_missing_source_path
test_breadth_empty_directory
test_source_paths_prefix_collision
test_source_paths_nested
test_amd64_platform_filter
test_project_without_name
test_direct_c_lib_example
test_external_target_commands
test_makefile_lib_zlib
test_plugin_fetch_zlib
test_posix_c_dynamic_library
test_dynamic_library_dependency
test_single_file_plugin_first_build
test_path_with_spaces
test_mini_regex_matches
test_compiler_detection_cc
test_dependency_upgrade_deep_diamond
test_subpackage_root_path_cache
test_ldc_cache_with_space
test_clang_multiple_sources
test_make_file_executable

printf '\n%d passed, %d failed, %d skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
if [ "$FAILED" -ne 0 ]; then
    printf 'Failed: %s\n' "${FAILED_NAMES[*]}"
    exit 1
fi
