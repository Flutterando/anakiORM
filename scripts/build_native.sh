#!/bin/sh
#
# build_native.sh — Build Rust native libraries for AnakiORM drivers.
#
# Uses a SINGLE Rust crate (rust/) with feature flags to compile
# each database driver separately.
#
# Usage:
#   ./scripts/build_native.sh sqlite          # Build SQLite for all platforms
#   ./scripts/build_native.sh sqlite --local  # Build SQLite for local platform only
#   ./scripts/build_native.sh all             # Build all drivers for all platforms
#   ./scripts/build_native.sh all --local     # Build all drivers for local platform only
#   ./scripts/build_native.sh --check         # Check if all dependencies are installed
#
# Requirements:
#   - Rust toolchain via rustup
#   - zig (brew install zig)
#   - cargo-zigbuild (cargo install cargo-zigbuild)
#   - Rust targets: rustup target add x86_64-apple-darwin x86_64-unknown-linux-gnu x86_64-pc-windows-gnu
#   - ladybug only: Docker for the Linux targets (see "Ladybug" below)
#   - grafeo only: a Rust toolchain 1.100 or newer (see "Grafeo" below)
#

set -eu

# Ensure cargo is in PATH (for rustup installations)
if [ -f "$HOME/.cargo/env" ]; then
  . "$HOME/.cargo/env"
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CRATE_DIR="$ROOT_DIR/rust"

DRIVERS="sqlite postgres mysql mssql redis mongodb neo4j ladybug grafeo"

# Targets for pub.dev distribution
ALL_TARGETS="aarch64-apple-darwin x86_64-apple-darwin x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-gnu"

# ─── Ladybug (embedded C++ engine) ───
#
# The ladybug driver links the engine's prebuilt static archive (liblbug.a)
# plus a vendored OpenSSL, and cargo-zigbuild cannot produce it:
#   - zig's clang fails to compile the vendored OpenSSL for x86_64;
#   - zig's linker refuses the engine archive on Linux, where it is built
#     with GCC against libstdc++ (zig only ships libc++);
#   - the engine publishes no archive for Windows GNU (MSVC only).
# So both macOS architectures are built with the Apple toolchain, the Linux
# ones inside a manylinux_2_28 container (GCC, glibc 2.28), and Windows is
# not built at all.
#
# The archive is downloaded from the engine's GitHub release and checked
# against the SHA-256 pinned here before anything links it. To move to a new
# engine version, change the version (and the `lbug` crate in Cargo.toml) and
# replace the four digests with the ones the release publishes.
LADYBUG_ENGINE_VERSION="0.24.0"
LADYBUG_ENGINE_URL="https://github.com/LadybugDB/ladybug/releases/download/v$LADYBUG_ENGINE_VERSION"
LADYBUG_TARGETS="aarch64-apple-darwin x86_64-apple-darwin x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu"
# The engine archives for macOS are built for 13.3 and newer.
LADYBUG_MACOS_MIN="13.3"

ladybug_engine_asset() {
  case "$1" in
    aarch64-apple-darwin) echo "liblbug-static-osx-arm64.tar.gz" ;;
    x86_64-apple-darwin) echo "liblbug-static-osx-x86_64.tar.gz" ;;
    x86_64-unknown-linux-gnu) echo "liblbug-static-linux-x86_64-compat.tar.gz" ;;
    aarch64-unknown-linux-gnu) echo "liblbug-static-linux-aarch64-compat.tar.gz" ;;
  esac
}

ladybug_engine_sha256() {
  case "$1" in
    aarch64-apple-darwin) echo "f2333b0103d8650a5cc39f481500e2e435c95a223f85202f9e890a5ff21f80b9" ;;
    x86_64-apple-darwin) echo "7c59c30ab068c998589203c442d6eca862944a39edb8ca558c111fb25e2dc49b" ;;
    x86_64-unknown-linux-gnu) echo "3d7f1b27a672ba15fcf752696e5f5c68196ad83ebbbcfb8d648be90e8d1b6ba0" ;;
    aarch64-unknown-linux-gnu) echo "759c4b2ac3fdee33582c0a85982bd7ca1126456fbb8731230bb66be8c3feccf4" ;;
  esac
}

# ─── Grafeo (embedded Rust engine) ───
#
# The grafeo driver is pure Rust and goes through the same pipeline as the
# network drivers, Windows included. What sets it apart is the compiler: the
# engine asks for a recent one (grafeo 0.6.4 needs Rust 1.100), newer than
# what the other drivers need. When the default toolchain is too old, the
# grafeo builds alone run with another installed toolchain: the one named in
# GRAFEO_RUST_TOOLCHAIN, or else the newest installed one that is new
# enough. The default toolchain and the other drivers are left as they are.
#
# To add such a toolchain next to the default one:
#   rustup toolchain install 1.100.1 --profile minimal
#   rustup target add --toolchain 1.100.1 x86_64-apple-darwin \
#     x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-gnu
#
# Keep the version in step with the `rust-version` of the `grafeo` crate
# pinned in Cargo.toml.
GRAFEO_MIN_RUST="1.100.0"

# Whether version $1 is at least version $2 (three numeric fields).
version_at_least() {
  for _i in 1 2 3; do
    _x="$(echo "$1" | cut -d. -f"$_i")"
    _y="$(echo "$2" | cut -d. -f"$_i")"
    if [ "${_x:-0}" -gt "${_y:-0}" ]; then
      return 0
    fi
    if [ "${_x:-0}" -lt "${_y:-0}" ]; then
      return 1
    fi
  done
  return 0
}

# The version of the rustc that toolchain $1 runs ("" for the default one),
# without any "-nightly" or "-beta" suffix. Empty when it cannot be run.
rustc_version_of() {
  if [ -n "$1" ]; then
    _out="$(rustup run "$1" rustc --version 2>/dev/null || true)"
  else
    _out="$(rustc --version 2>/dev/null || true)"
  fi
  echo "$_out" | cut -d' ' -f2 | cut -d- -f1
}

# Prints the toolchain the grafeo driver is built with: nothing when the
# default one is new enough, a toolchain name otherwise. Fails when no
# installed toolchain is new enough.
grafeo_toolchain() {
  if [ -n "${GRAFEO_RUST_TOOLCHAIN:-}" ]; then
    _v="$(rustc_version_of "$GRAFEO_RUST_TOOLCHAIN")"
    if [ -z "$_v" ] || ! version_at_least "$_v" "$GRAFEO_MIN_RUST"; then
      print_error "GRAFEO_RUST_TOOLCHAIN=$GRAFEO_RUST_TOOLCHAIN is Rust ${_v:-not installed}; grafeo needs $GRAFEO_MIN_RUST or newer" >&2
      return 1
    fi
    echo "$GRAFEO_RUST_TOOLCHAIN"
    return 0
  fi
  _v="$(rustc_version_of "")"
  if [ -n "$_v" ] && version_at_least "$_v" "$GRAFEO_MIN_RUST"; then
    return 0
  fi
  _best=""
  _best_v="0.0.0"
  for _tc in $(rustup toolchain list 2>/dev/null | cut -d' ' -f1); do
    _tv="$(rustc_version_of "$_tc")"
    if [ -n "$_tv" ] && version_at_least "$_tv" "$GRAFEO_MIN_RUST" \
       && version_at_least "$_tv" "$_best_v"; then
      _best="$_tc"
      _best_v="$_tv"
    fi
  done
  if [ -z "$_best" ]; then
    print_error "grafeo needs Rust $GRAFEO_MIN_RUST or newer; the default toolchain is ${_v:-unknown} and no other installed one is new enough" >&2
    print_info "  Install one next to it: rustup toolchain install 1.100.1 --profile minimal" >&2
    return 1
  fi
  echo "$_best"
}

# Prints the toolchain a driver must be built with, nothing for the default.
driver_toolchain() {
  case "$1" in
    grafeo) grafeo_toolchain ;;
    *) : ;;
  esac
}

# Fails, saying how to fix it, when toolchain $1 lacks the standard library
# for target $2.
require_toolchain_target() {
  if rustup target list --installed --toolchain "$1" 2>/dev/null | grep -q "^$2$"; then
    return 0
  fi
  print_error "toolchain $1 has no standard library for $2"
  print_info "  Install: rustup target add --toolchain $1 $2"
  return 1
}

# Targets a driver is built for.
driver_targets() {
  case "$1" in
    ladybug) echo "$LADYBUG_TARGETS" ;;
    *) echo "$ALL_TARGETS" ;;
  esac
}

driver_supports_target() {
  for _t in $(driver_targets "$1"); do
    if [ "$_t" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

# ─── Target metadata (no associative arrays — POSIX compatible) ───

target_os() {
  case "$1" in
    aarch64-apple-darwin|x86_64-apple-darwin) echo "darwin" ;;
    x86_64-unknown-linux-gnu|aarch64-unknown-linux-gnu) echo "linux" ;;
    x86_64-pc-windows-gnu) echo "windows" ;;
  esac
}

target_arch() {
  case "$1" in
    aarch64-apple-darwin|aarch64-unknown-linux-gnu) echo "arm64" ;;
    x86_64-apple-darwin|x86_64-unknown-linux-gnu|x86_64-pc-windows-gnu) echo "x64" ;;
  esac
}

target_ext() {
  case "$1" in
    aarch64-apple-darwin|x86_64-apple-darwin) echo "dylib" ;;
    x86_64-unknown-linux-gnu|aarch64-unknown-linux-gnu) echo "so" ;;
    x86_64-pc-windows-gnu) echo "dll" ;;
  esac
}

target_prefix() {
  case "$1" in
    x86_64-pc-windows-gnu) echo "" ;;
    *) echo "lib" ;;
  esac
}

# ─── Helper Functions ───

print_info() {
  printf "${BLUE}ℹ${NC} %s\n" "$1"
}

print_success() {
  printf "${GREEN}✓${NC} %s\n" "$1"
}

print_warning() {
  printf "${YELLOW}⚠${NC} %s\n" "$1"
}

print_error() {
  printf "${RED}✗${NC} %s\n" "$1"
}

print_header() {
  printf "\n${BLUE}═══════════════════════════════════════════${NC}\n"
  printf "${BLUE} %s${NC}\n" "$1"
  printf "${BLUE}═══════════════════════════════════════════${NC}\n"
}

# ─── Dependency Check ───

check_dependencies() {
  print_header "Checking Dependencies"
  
  all_ok=true
  
  # Check rustup
  if command -v rustup >/dev/null 2>&1; then
    version=$(rustup --version 2>&1 | head -1)
    print_success "rustup: $version"
  else
    print_error "rustup: NOT FOUND"
    print_info "  Install: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
    all_ok=false
  fi
  
  # Check cargo
  if command -v cargo >/dev/null 2>&1; then
    version=$(cargo --version)
    print_success "cargo: $version"
  else
    print_error "cargo: NOT FOUND"
    all_ok=false
  fi
  
  # Check zig
  if command -v zig >/dev/null 2>&1; then
    version=$(zig version)
    print_success "zig: $version"
  else
    print_error "zig: NOT FOUND"
    print_info "  Install: brew install zig"
    all_ok=false
  fi
  
  # Check cargo-zigbuild
  zigbuild_path="$HOME/.cargo/bin/cargo-zigbuild"
  if [ -x "$zigbuild_path" ]; then
    version=$("$zigbuild_path" --version 2>&1)
    print_success "cargo-zigbuild: $version"
  elif command -v cargo-zigbuild >/dev/null 2>&1; then
    version=$(cargo-zigbuild --version 2>&1)
    print_success "cargo-zigbuild: $version"
  else
    print_error "cargo-zigbuild: NOT FOUND"
    print_info "  Install: cargo install cargo-zigbuild"
    all_ok=false
  fi
  
  # Check Docker (optional: only the ladybug Linux targets are built in a
  # container)
  if command -v docker >/dev/null 2>&1; then
    print_success "docker: $(docker --version 2>&1 | head -1)"
  else
    print_warning "docker: NOT FOUND (needed only for the ladybug Linux targets)"
  fi

  # Check the toolchain of the grafeo driver (optional: only that driver
  # needs a newer compiler than the default one)
  if grafeo_tc="$(grafeo_toolchain 2>/dev/null)"; then
    if [ -z "$grafeo_tc" ]; then
      print_success "grafeo toolchain: the default one (Rust $(rustc_version_of ""))"
    else
      print_success "grafeo toolchain: $grafeo_tc (Rust $(rustc_version_of "$grafeo_tc"))"
      for target in $ALL_TARGETS; do
        if ! rustup target list --installed --toolchain "$grafeo_tc" 2>/dev/null | grep -q "^$target$"; then
          print_warning "  $target: not installed for $grafeo_tc (rustup target add --toolchain $grafeo_tc $target)"
        fi
      done
    fi
  else
    print_warning "grafeo toolchain: NOT FOUND (Rust $GRAFEO_MIN_RUST or newer, needed only for the grafeo driver)"
    print_info "  Install: rustup toolchain install 1.100.1 --profile minimal"
  fi

  # Check Rust targets
  echo ""
  print_info "Checking Rust targets..."
  installed_targets=$(rustup target list --installed 2>/dev/null || echo "")
  
  for target in $ALL_TARGETS; do
    if echo "$installed_targets" | grep -q "^$target$"; then
      print_success "  $target"
    else
      print_error "  $target: NOT INSTALLED"
      print_info "    Install: rustup target add $target"
      all_ok=false
    fi
  done
  
  echo ""
  if $all_ok; then
    print_success "All dependencies are installed!"
    return 0
  else
    print_error "Some dependencies are missing. Install them and try again."
    return 1
  fi
}

# ─── Functions ───

detect_local_target() {
  _os="$(uname -s)"
  _arch="$(uname -m)"

  case "$_os" in
    Darwin)
      case "$_arch" in
        arm64) echo "aarch64-apple-darwin" ;;
        x86_64) echo "x86_64-apple-darwin" ;;
        *) echo "unknown" ;;
      esac
      ;;
    Linux)
      case "$_arch" in
        x86_64) echo "x86_64-unknown-linux-gnu" ;;
        aarch64) echo "aarch64-unknown-linux-gnu" ;;
        *) echo "unknown" ;;
      esac
      ;;
    *)
      echo "unknown"
      ;;
  esac
}

# macOS: pin the SDK to the newest non-beta release available. Linking
# against a beta SDK (e.g. MacOSX27 from an Xcode beta) stamps
# LC_BUILD_VERSION sdk 27.x and the shipping dyld then rejects the dylib
# with "mis-aligned LINKEDIT string pool" (anaki_postgres 0.1.8).
pin_macos_sdk() {
  if [ -n "${SDKROOT:-}" ]; then
    return 0
  fi
  for _sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk \
              /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.sdk; do
    if [ -d "$_sdk" ]; then
      export SDKROOT="$_sdk"
      print_info "Using SDKROOT=$_sdk"
      break
    fi
  done
  # cargo does not track SDKROOT: touch a source to force a relink
  touch "$CRATE_DIR/src/lib.rs"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Makes sure the engine archive for a target is on disk and matches its
# pinned digest. Leaves liblbug.a and its headers in $LADYBUG_ENGINE_DIR.
fetch_ladybug_engine() {
  _target="$1"
  _asset="$(ladybug_engine_asset "$_target")"
  _want="$(ladybug_engine_sha256 "$_target")"
  LADYBUG_ENGINE_DIR="$CRATE_DIR/target/ladybug-engine/$LADYBUG_ENGINE_VERSION/$_target"

  if [ -f "$LADYBUG_ENGINE_DIR/liblbug.a" ] && [ -f "$LADYBUG_ENGINE_DIR/.sha256" ] \
     && [ "$(cat "$LADYBUG_ENGINE_DIR/.sha256")" = "$_want" ]; then
    return 0
  fi

  rm -rf "$LADYBUG_ENGINE_DIR"
  mkdir -p "$LADYBUG_ENGINE_DIR"
  _archive="$LADYBUG_ENGINE_DIR/$_asset"
  print_info "Downloading $_asset (engine $LADYBUG_ENGINE_VERSION)..."
  if ! curl -fsSL -o "$_archive" "$LADYBUG_ENGINE_URL/$_asset"; then
    print_error "Could not download $LADYBUG_ENGINE_URL/$_asset"
    return 1
  fi
  _got="$(sha256_of "$_archive")"
  if [ "$_got" != "$_want" ]; then
    print_error "$_asset does not match its pinned SHA-256"
    print_info "  expected: $_want"
    print_info "  got:      $_got"
    rm -rf "$LADYBUG_ENGINE_DIR"
    return 1
  fi
  tar -xzf "$_archive" -C "$LADYBUG_ENGINE_DIR"
  rm -f "$_archive"
  if [ ! -f "$LADYBUG_ENGINE_DIR/liblbug.a" ]; then
    print_error "$_asset holds no liblbug.a"
    return 1
  fi
  echo "$_want" > "$LADYBUG_ENGINE_DIR/.sha256"
}

# Builds the ladybug driver for one target and leaves the path of the
# library in $built_lib. See the "Ladybug" notes at the top of this file.
build_ladybug_for_target() {
  _target="$1"
  fetch_ladybug_engine "$_target" || return 1

  # The engine's build script would otherwise pick up a system OpenSSL
  # (Homebrew's, on a Mac) and make the dylib depend on it at run time. An
  # empty OPENSSL_DIR leaves only the vendored static copy to link.
  _no_openssl="$CRATE_DIR/target/no-system-openssl"
  mkdir -p "$_no_openssl"
  _log="$CRATE_DIR/target/ladybug-build-$_target.log"

  case "$_target" in
    *-apple-darwin)
      if [ "$(uname -s)" != "Darwin" ]; then
        print_error "ladybug for $_target can only be built on macOS"
        return 1
      fi
      pin_macos_sdk
      if ! env LBUG_LIBRARY_DIR="$LADYBUG_ENGINE_DIR" \
               LBUG_INCLUDE_DIR="$LADYBUG_ENGINE_DIR" \
               OPENSSL_DIR="$_no_openssl" \
               MACOSX_DEPLOYMENT_TARGET="$LADYBUG_MACOS_MIN" \
           cargo build --release \
             --manifest-path "$CRATE_DIR/Cargo.toml" \
             --target "$_target" \
             --features ladybug > "$_log" 2>&1; then
        tail -30 "$_log"
        print_error "cargo build failed for ladybug ($_target), full log: $_log"
        return 1
      fi
      tail -2 "$_log"
      built_lib="$CRATE_DIR/target/$_target/release/libanaki_native.dylib"
      ;;
    *-unknown-linux-gnu)
      if ! command -v docker >/dev/null 2>&1; then
        print_error "ladybug for $_target needs Docker (manylinux_2_28 container)"
        return 1
      fi
      case "$_target" in
        x86_64-*) _march="x86_64"; _platform="linux/amd64" ;;
        *) _march="aarch64"; _platform="linux/arm64" ;;
      esac
      _work="target/manylinux/$_march"
      _engine_rel="target/ladybug-engine/$LADYBUG_ENGINE_VERSION/$_target"
      mkdir -p "$CRATE_DIR/$_work"
      # The container keeps its own toolchain and target directory under
      # rust/target, so a second run is incremental. perl-core is what the
      # vendored OpenSSL build needs on top of the image.
      if ! docker run --rm --platform "$_platform" \
             -v "$CRATE_DIR":/src -w /src \
             -e RUST_VERSION="$(rustc --version | cut -d' ' -f2)" \
             -e RUSTUP_HOME="/src/$_work/rustup" \
             -e CARGO_HOME="/src/$_work/cargo" \
             -e CARGO_TARGET_DIR="/src/$_work/target" \
             -e LBUG_LIBRARY_DIR="/src/$_engine_rel" \
             -e LBUG_INCLUDE_DIR="/src/$_engine_rel" \
             -e OPENSSL_DIR="/src/target/no-system-openssl" \
             -e HOST_OWNER="$(id -u):$(id -g)" \
             -e WORK_DIR="/src/$_work" \
             "quay.io/pypa/manylinux_2_28_$_march" sh -c '
               set -e
               perl -MIPC::Cmd -e1 2>/dev/null || yum install -y -q perl-core >/dev/null
               if [ ! -x "$CARGO_HOME/bin/cargo" ]; then
                 curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs \
                   | sh -s -- -y -q --profile minimal --default-toolchain "$RUST_VERSION" --no-modify-path
               fi
               export PATH="$CARGO_HOME/bin:$PATH"
               status=0
               cargo build --release --features ladybug || status=$?
               chown -R "$HOST_OWNER" "$WORK_DIR" 2>/dev/null || true
               exit $status
             ' > "$_log" 2>&1; then
        tail -30 "$_log"
        print_error "container build failed for ladybug ($_target), full log: $_log"
        return 1
      fi
      tail -2 "$_log"
      built_lib="$CRATE_DIR/$_work/target/release/libanaki_native.so"
      ;;
    *)
      print_error "ladybug is not built for $_target"
      return 1
      ;;
  esac
}

build_driver_for_target() {
  driver="$1"
  target="$2"
  native_libs_dir="$ROOT_DIR/packages/anaki_$driver/native_libs"

  os_str="$(target_os "$target")"
  arch_str="$(target_arch "$target")"
  ext="$(target_ext "$target")"
  prefix="$(target_prefix "$target")"

  output_name="${prefix}anaki_${driver}-${os_str}-${arch_str}.${ext}"

  print_info "Building anaki_$driver for $target..."

  local_target="$(detect_local_target)"
  built_lib=""

  # A driver may need another toolchain than the default one (grafeo): the
  # rustup proxies pick it up from RUSTUP_TOOLCHAIN.
  toolchain="$(driver_toolchain "$driver")" || return 1
  if [ -n "$toolchain" ]; then
    require_toolchain_target "$toolchain" "$target" || return 1
    print_info "Using toolchain $toolchain"
  fi

  # Build the unified crate with the driver's feature flag
  if [ "$driver" = "ladybug" ]; then
    build_ladybug_for_target "$target" || return 1
  elif [ "$target" = "$local_target" ]; then
    # Local target: use regular cargo build.
    if [ "$os_str" = "darwin" ]; then
      pin_macos_sdk
    fi
    if ! env ${toolchain:+RUSTUP_TOOLCHAIN="$toolchain"} cargo build --release \
      --manifest-path "$CRATE_DIR/Cargo.toml" \
      --target "$target" \
      --features "$driver" 2>&1 | tail -15; then :; fi
    # `| tail` hides cargo's exit status: verify the artifact is fresher than
    # the sources, otherwise a stale dylib of ANOTHER driver gets shipped.
    if [ -n "$(find "$CRATE_DIR/src" -newer "$CRATE_DIR/target/$target/release/libanaki_native.$ext" 2>/dev/null)" ]; then
      print_error "cargo build failed for $driver ($target): artifact older than sources"
      return 1
    fi
  else
    # Cross-compilation: use cargo-zigbuild
    zigbuild_cmd="$HOME/.cargo/bin/cargo-zigbuild"
    if [ ! -x "$zigbuild_cmd" ]; then
      zigbuild_cmd="cargo-zigbuild"
      if ! command -v "$zigbuild_cmd" >/dev/null 2>&1; then
        print_error "'cargo-zigbuild' not installed. Install with: cargo install cargo-zigbuild"
        print_info "Skipping cross-compilation for $target"
        return 1
      fi
    fi
    # The output goes to a file so that the exit status is the build's own:
    # behind `| tail` a failed build went unnoticed and the artifact the
    # previous driver left in the target directory was shipped in its place.
    _log="$CRATE_DIR/target/build-$driver-$target.log"
    mkdir -p "$CRATE_DIR/target"
    # aarch64 Linux links through zigcc_filter.sh, which drops a linker
    # argument recent compilers pass and zig refuses (see that script). A
    # `--config` on the command line wins over the linker cargo-zigbuild
    # sets in the environment, and the filter then calls that one.
    set --
    if [ "$target" = "aarch64-unknown-linux-gnu" ]; then
      set -- --config "target.$target.linker='$SCRIPT_DIR/zigcc_filter.sh'"
    fi
    if ! env ${toolchain:+RUSTUP_TOOLCHAIN="$toolchain"} "$zigbuild_cmd" zigbuild --release \
      --manifest-path "$CRATE_DIR/Cargo.toml" \
      --target "$target" \
      --features "$driver" "$@" > "$_log" 2>&1; then
      tail -15 "$_log"
      print_error "cargo zigbuild failed for $driver ($target), full log: $_log"
      return 1
    fi
    tail -5 "$_log"
  fi

  # The crate name is "anaki_native", so the output is libanaki_native.{ext}
  if [ -n "$built_lib" ]; then
    : # set by the driver's own build above
  elif [ "$ext" = "dll" ]; then
    built_lib="$CRATE_DIR/target/$target/release/anaki_native.$ext"
  else
    built_lib="$CRATE_DIR/target/$target/release/libanaki_native.$ext"
  fi

  if [ ! -f "$built_lib" ]; then
    print_error "Built library not found at: $built_lib"
    print_info "Searching in $CRATE_DIR/target/$target/release/..."
    find "$CRATE_DIR/target/$target/release/" -maxdepth 1 \( -name "*.so" -o -name "*.dylib" -o -name "*.dll" \) 2>/dev/null || true
    return 1
  fi

  # Copy and rename to the driver-specific name in the Dart package
  mkdir -p "$native_libs_dir"
  cp "$built_lib" "$native_libs_dir/$output_name"

  size=$(du -h "$native_libs_dir/$output_name" | cut -f1)
  print_success "$output_name ($size)"
}

build_driver() {
  driver="$1"
  shift

  print_header "Building: anaki_$driver (--features $driver)"

  for target in "$@"; do
    if ! driver_supports_target "$driver" "$target"; then
      print_warning "anaki_$driver is not built for $target, skipping"
      continue
    fi
    build_driver_for_target "$driver" "$target"
  done
}

# ─── Main ───

DRIVER_ARG="${1:-}"
LOCAL_ONLY=false

# Handle --check flag
if [ "$DRIVER_ARG" = "--check" ]; then
  check_dependencies
  exit $?
fi

if [ -z "$DRIVER_ARG" ]; then
  echo "Usage: $0 <driver|all> [--local]"
  echo "       $0 --check"
  echo ""
  echo "Drivers: $DRIVERS"
  echo ""
  echo "Options:"
  echo "  --local    Build only for current platform"
  echo "  --check    Verify all dependencies are installed"
  echo ""
  echo "Examples:"
  echo "  $0 sqlite          # Build SQLite for all platforms"
  echo "  $0 sqlite --local  # Build SQLite for local platform only"
  echo "  $0 all             # Build all drivers for all platforms"
  echo "  $0 all --local     # Build all drivers for local platform"
  echo "  $0 --check         # Check dependencies"
  exit 1
fi

if [ "${2:-}" = "--local" ]; then
  LOCAL_ONLY=true
fi

# Determine targets
if $LOCAL_ONLY; then
  LOCAL_TARGET="$(detect_local_target)"
  if [ "$LOCAL_TARGET" = "unknown" ]; then
    print_error "Could not detect local platform."
    exit 1
  fi
  TARGETS="$LOCAL_TARGET"
  print_info "Mode: local only ($LOCAL_TARGET)"
else
  TARGETS="$ALL_TARGETS"
  print_info "Mode: all platforms (cross-compilation via cargo-zigbuild; ladybug via Apple toolchain + Docker)"
fi

# Determine drivers
if [ "$DRIVER_ARG" = "all" ]; then
  SELECTED_DRIVERS="$DRIVERS"
else
  # Validate driver name
  VALID=false
  for d in $DRIVERS; do
    if [ "$d" = "$DRIVER_ARG" ]; then
      VALID=true
      break
    fi
  done
  if ! $VALID; then
    print_error "Unknown driver '$DRIVER_ARG'. Available: $DRIVERS"
    exit 1
  fi
  SELECTED_DRIVERS="$DRIVER_ARG"
fi

print_info "Drivers: $SELECTED_DRIVERS"
print_info "Crate: $CRATE_DIR"

# Build each driver
for driver in $SELECTED_DRIVERS; do
  # shellcheck disable=SC2086
  build_driver "$driver" $TARGETS
done

print_header "Build Summary"

for driver in $SELECTED_DRIVERS; do
  native_dir="$ROOT_DIR/packages/anaki_$driver/native_libs"
  if [ -d "$native_dir" ]; then
    printf "\n${GREEN}anaki_$driver:${NC}\n"
    for file in "$native_dir"/*; do
      if [ -f "$file" ]; then
        filename=$(basename "$file")
        size=$(du -h "$file" | cut -f1)
        printf "  ${GREEN}✓${NC} %s (%s)\n" "$filename" "$size"
      fi
    done
  fi
done

echo ""
print_success "Build complete!"
