#!/bin/sh
# Profile-guided optimized release build of fastroute.
#
#   scripts/build-pgo.sh [--native] [--target TRIPLE] [--zig]
#
# 1. builds an instrumented binary (target dir $PGO_DIR/gen),
# 2. runs it on a few benchmark boards (training set below),
# 3. merges the profiles with llvm-profdata and builds the optimized binary
#    ($PGO_DIR/use/[TRIPLE/]release/fastroute).
#
# --native   also passes `-C target-cpu=native` (the binary then only runs on CPUs like the
#            build machine).
# --target   builds for TRIPLE. The instrumented binary has to run, so TRIPLE must run on the
#            build machine: build each release target on its own platform.
# --zig      builds with `cargo zigbuild` against glibc 2.17, as scripts/build-linux.sh does
#            (Linux targets only).
#
# A profile only applies to a build with the same cargo invocation: `--target` changes the
# symbol hashes, so a profile recorded without it matches almost nothing in a `--target` build.
# The optimized build therefore counts the functions LLVM found no profile for and fails if
# the profile does not fit (PGO_MAX_UNPROFILED, default 50; a matching profile leaves 0).
#
# Needs `rustup component add llvm-tools-preview` and the benchmark fixtures in
# reference/freerouting (or FASTROUTE_FIXTURES). PGO does not change results (same code,
# different optimization decisions; float semantics are unaffected).
set -eu
# Profile settings are part of cargo's symbol hashes, so both builds must use the same ones: a
# stripped optimized build does not match an unstripped instrumented one. Strip the finished
# binary instead (a stripped instrumented binary also crashes at start on macOS).
export CARGO_PROFILE_RELEASE_STRIP=none
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PGO_DIR=${PGO_DIR:-$ROOT/target/pgo}
FX=${FASTROUTE_FIXTURES:-$ROOT/reference/freerouting/scripts/benchmark/fixtures}
MAX_UNPROFILED=${PGO_MAX_UNPROFILED:-50}
# Extra flags for both builds (e.g. `-C target-feature=+crt-static`): RUSTFLAGS is set here,
# which overrides any target rustflags from the cargo configuration.
EXTRA=${PGO_EXTRA_RUSTFLAGS:-}
# Extra flags for the instrumented build only. On macOS: mimalloc crashes in the instrumented
# binary (EXC_BAD_ACCESS when it sets up a new thread), so `--cfg fastroute_system_alloc`
# builds it with the system allocator (PGO does not profile mimalloc's C code); and the linker's
# -dead_strip drops the profile records of functions inlined everywhere, which
# `-C link-dead-code` prevents. RUSTFLAGS do not change the symbol hashes.
GEN_EXTRA=${PGO_GEN_RUSTFLAGS:-}
TRIPLE=""
ZIG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --native) EXTRA="$EXTRA -C target-cpu=native" ;;
    --target) TRIPLE=$2; shift ;;
    --zig) ZIG=1 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[ "$ZIG" = 0 ] || [ -n "$TRIPLE" ] || { echo "--zig needs --target" >&2; exit 2; }
# Git Bash on Windows: rustc reads the paths in RUSTFLAGS as Windows paths.
if command -v cygpath > /dev/null 2>&1; then PGO_DIR=$(cygpath -m "$PGO_DIR"); fi
PROFDATA=$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin/llvm-profdata
[ -x "$PROFDATA" ] || [ -x "$PROFDATA.exe" ] || { echo "llvm-profdata not found: rustup component add llvm-tools-preview" >&2; exit 1; }
[ -d "$FX" ] || { echo "benchmark fixtures not found: $FX" >&2; exit 1; }

# The same cargo command for both builds, so the profile matches the optimized build: a plain
# `cargo build --target` changes the symbol hashes compared with `cargo zigbuild`, and the
# profile then matches nothing. With --zig the instrumented build still runs through zigbuild
# but links with the system C compiler (ZIG_GEN_LINKER, default cc): `zig cc` cannot link the
# profiling runtime (it reads rustc's `-u __llvm_profile_runtime` as a file name), and the
# instrumented binary only has to run on this machine. RUSTFLAGS do not change the hashes.
build() {
  if [ "$ZIG" = 1 ]; then
    cargo zigbuild --release -p fastroute --manifest-path "$ROOT/Cargo.toml" --target "$TRIPLE.2.17"
  elif [ -n "$TRIPLE" ]; then
    cargo build --release -p fastroute --manifest-path "$ROOT/Cargo.toml" --target "$TRIPLE"
  else
    cargo build --release -p fastroute --manifest-path "$ROOT/Cargo.toml"
  fi
}
exe() { # $1: target dir
  dir=$1${TRIPLE:+/$TRIPLE}/release
  if [ -x "$dir/fastroute.exe" ]; then echo "$dir/fastroute.exe"; else echo "$dir/fastroute"; fi
}

rm -rf "$PGO_DIR/profiles"; mkdir -p "$PGO_DIR/profiles"
echo "== instrumented build"
GEN_LINKER=""
if [ "$ZIG" = 1 ]; then
  # The C code (mimalloc) is compiled with the same compiler that links, or the binary crashes.
  GEN_LINKER="-C linker=${ZIG_GEN_LINKER:-cc}"
  CC_VAR="CC_$(echo "$TRIPLE" | tr '-' '_')"
  export "$CC_VAR=${ZIG_GEN_LINKER:-cc}"
fi
# The instrumented binary is never shipped: give it a larger main-thread stack on Windows
# (1 MB by default, and instrumentation makes every frame larger).
case "$TRIPLE" in
  *-windows-msvc) GEN_LINKER="$GEN_LINKER -C link-arg=/STACK:67108864" ;;
esac
RUSTFLAGS="-C profile-generate=$PGO_DIR/profiles $EXTRA $GEN_EXTRA $GEN_LINKER" CARGO_TARGET_DIR="$PGO_DIR/gen" build
if [ "$ZIG" = 1 ]; then unset "$CC_VAR"; fi
BIN=$(exe "$PGO_DIR/gen")
OUT=$(mktemp -d)
train() {
  echo "== training: $*"
  status=0
  # Instrumented frames are larger: give spawned threads more stack than the 2 MB default.
  RUST_MIN_STACK=67108864 "$BIN" -do "$OUT/x.ses" "$@" > "$OUT/log" 2>&1 || status=$?
  if [ "$status" != 0 ]; then
    echo "training run failed (exit $status); last output:" >&2
    tail -20 "$OUT/log" >&2
    exit 1
  fi
}
# Parity mode (byte-identical Freerouting results).
train --parity -de "$FX/DAC2020_boards/DAC2020_bm06.dsn"
train --parity -de "$FX/DAC2020_boards/DAC2020_bm11.dsn"
train --parity -de "$FX/DAC2020_boards/DAC2020_bm11.dsn" --optimizer-mode=parallel --router.optimizer.max_threads=4
train --parity -de "$FX/KiCad_10_demos/interf_u.dsn" --router.optimizer.enabled=false
train --parity -de "$FX/KiCad_10_demos/CM5_MINIMA_3.dsn" --router.optimizer.enabled=false -mp 1
train --parity -de "$FX/KiCad_10_demos/multichannel_mixer.dsn" --router.optimizer.enabled=false
# The default pipeline (enhancements, multi-start), which most callers run.
train --time-limit-mode=count -de "$FX/DAC2020_boards/DAC2020_bm11.dsn"
train --time-limit-mode=count -de "$FX/KiCad_10_demos/pic_programmer.dsn"
rm -rf "$OUT"
"$PROFDATA" merge -o "$PGO_DIR/merged.profdata" "$PGO_DIR/profiles" || {
  echo "profiles written:" >&2; ls -la "$PGO_DIR/profiles" >&2; exit 1
}

echo "== optimized build"
LOG="$PGO_DIR/use.log"
RUSTFLAGS="-C profile-use=$PGO_DIR/merged.profdata -Cllvm-args=-pgo-warn-missing-function=true $EXTRA" \
  CARGO_TARGET_DIR="$PGO_DIR/use" build 2>&1 | tee "$LOG" | grep -v 'no profile data available for function' || true
[ -x "$(exe "$PGO_DIR/use")" ] || { echo "optimized build failed, see $LOG" >&2; exit 1; }
UNPROFILED=$(grep -c 'no profile data available for function' "$LOG" || true)
echo "functions without profile data: $UNPROFILED"
if [ "$UNPROFILED" -gt "$MAX_UNPROFILED" ]; then
  echo "the profile does not match this build ($UNPROFILED functions unprofiled, limit $MAX_UNPROFILED); some of them:" >&2
  grep 'no profile data available for function' "$LOG" | sed 's/.*for function //' | head -40 >&2
  exit 1
fi
echo "built $(exe "$PGO_DIR/use")"
