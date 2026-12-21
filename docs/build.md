# Anaki ORM — Build Guide

> How to compile native libraries for all platforms

---

## 1. Prerequisites

### 1.1 Rust via rustup

Rust must be installed via `rustup` (not via Homebrew):

```bash
# Check if rustup is installed
rustup --version

# If not installed:
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

### 1.2 Zig

Zig is used as the cross-compilation toolchain:

```bash
# macOS
brew install zig

# Linux (Ubuntu/Debian)
sudo apt install zig

# Verify installation
zig version
```

### 1.3 cargo-zigbuild

Tool that integrates Zig with Cargo for cross-compilation:

```bash
cargo install cargo-zigbuild

# Verify installation
cargo zigbuild --version
```

### 1.4 Rust Targets

Add compilation targets for each platform:

```bash
rustup target add aarch64-apple-darwin   # macOS ARM64
rustup target add x86_64-apple-darwin    # macOS x64
rustup target add x86_64-unknown-linux-gnu  # Linux x64
rustup target add x86_64-pc-windows-gnu  # Windows x64
```

### 1.5 Verify Everything

Use the script to verify all dependencies are installed:

```bash
./scripts/build_native.sh --check
```

Expected output:
```
═══════════════════════════════════════════
 Checking Dependencies
═══════════════════════════════════════════
✓ rustup: rustup 1.29.0
✓ cargo: cargo 1.94.1
✓ zig: 0.15.2
✓ cargo-zigbuild: cargo-zigbuild 0.22.1

ℹ Checking Rust targets...
✓   aarch64-apple-darwin
✓   x86_64-apple-darwin
✓   x86_64-unknown-linux-gnu
✓   x86_64-pc-windows-gnu

✓ All dependencies are installed!
```

---

## 2. Compilation

### 2.1 Local Build (Development)

To compile only for the current platform:

```bash
# A specific driver
./scripts/build_native.sh sqlite --local

# All drivers
./scripts/build_native.sh all --local
```

### 2.2 Cross-Platform Build

To compile for all platforms (requires zig + cargo-zigbuild):

```bash
# A specific driver
./scripts/build_native.sh sqlite

# All drivers
./scripts/build_native.sh all
```

### 2.3 Release Build (pub.dev)

To prepare a complete release:

```bash
./scripts/build_release.sh
```

This script:
1. Verifies all dependencies
2. Compiles all drivers for all platforms
3. Verifies all binaries were generated
4. Shows a summary with sizes

### 2.4 Ladybug (embedded C++ engine)

`ladybug` is the one driver that cargo-zigbuild cannot build. It links
LadybugDB's prebuilt static library (`liblbug.a`, C++) and a vendored
OpenSSL 3 (the series the engine is compiled against, which is why
`openssl-sys` is held below 0.9.119 in `rust/Cargo.toml`), and:

- zig's clang fails to compile the vendored OpenSSL for x86_64;
- zig's linker refuses the engine archive on Linux, where it is built with
  GCC against `libstdc++`;
- the engine publishes no library for Windows GNU (MSVC only).

So `build_native.sh ladybug` takes another route for each target:

| Target | How | Needs |
|--------|-----|-------|
| macOS arm64, x64 | `cargo build` with the Apple toolchain, deployment target 13.3 | a Mac |
| Linux x64, arm64 | `cargo build` inside a `quay.io/pypa/manylinux_2_28` container (GCC, glibc 2.28) | Docker |
| Windows x64 | not built | a Windows MSVC builder, not set up yet |

The script downloads the engine archive of the pinned version from the
LadybugDB GitHub release and checks it against a SHA-256 written in the
script before linking it. The container keeps its own Rust toolchain and
target directory under `rust/target/manylinux/`, so only the first run is
slow.

The Linux libraries depend on `libstdc++.so.6` and `libgcc_s.so.1` at run
time, on top of glibc. Both are part of the usual Debian, Ubuntu and Fedora
images (including `debian:bookworm-slim`, used in the Docker AOT guide).

To move to a new engine version, change it in three places that must agree:
`lbug` in `rust/Cargo.toml`, `LBUG_VERSION` in `rust/.cargo/config.toml`
(used by plain `cargo build`/`cargo test`), and `LADYBUG_ENGINE_VERSION` with
its four digests in `scripts/build_native.sh`.

### 2.5 Grafeo (embedded Rust engine, newer compiler)

`grafeo` is pure Rust and takes the usual route: `cargo build` for the local
target and cargo-zigbuild for the other four, Windows included. Two things
set it apart.

**The compiler.** The engine asks for a recent Rust (grafeo 0.6.4 needs
1.100), newer than what the other drivers need. When the default toolchain is
older, `build_native.sh grafeo` builds with another installed toolchain and
leaves the default one alone: the one named in `GRAFEO_RUST_TOOLCHAIN`, or
else the newest installed one that is new enough. To add one next to the
default:

```bash
rustup toolchain install 1.100.1 --profile minimal
rustup target add --toolchain 1.100.1 x86_64-apple-darwin \
  x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-gnu
```

`./scripts/build_native.sh --check` says which toolchain the grafeo builds
will use. Outside the script, name it yourself:
`cargo +1.100.1 test --features grafeo`. The other features keep building
with the default toolchain: cargo only checks the compiler version of the
crates it actually compiles.

**The aarch64 Linux link.** Recent compilers (1.100 does, 1.94 does not)
pass `-Wl,--fix-cortex-a53-843419` when they link for aarch64 Linux, and
zig's linker refuses it. cargo-zigbuild drops the argument itself from 0.23
on. So that the build does not depend on the installed version,
`build_native.sh` links that target through `scripts/zigcc_filter.sh`, which
removes the one argument and calls the linker cargo-zigbuild set up. It
applies to every driver and changes nothing when the argument is absent.

To move to a new engine version, change `grafeo` and `grafeo-common` in
`rust/Cargo.toml` (they move together) and `GRAFEO_MIN_RUST` in
`scripts/build_native.sh` to the `rust-version` the new release declares.

---

## 3. Available Drivers

| Driver | Feature Flag | Rust Crate |
|--------|--------------|------------|
| `sqlite` | `--features sqlite` | sqlx |
| `postgres` | `--features postgres` | sqlx |
| `mysql` | `--features mysql` | sqlx |
| `mssql` | `--features mssql` | tiberius |
| `ladybug` | `--features ladybug` | lbug (see 2.4) |
| `grafeo` | `--features grafeo` | grafeo (see 2.5) |

---

## 4. Supported Platforms

| Platform | Target | Extension |
|------------|--------|----------|
| macOS ARM64 | `aarch64-apple-darwin` | `.dylib` |
| macOS x64 | `x86_64-apple-darwin` | `.dylib` |
| Linux x64 | `x86_64-unknown-linux-gnu` | `.so` |
| Windows x64 | `x86_64-pc-windows-gnu` | `.dll` |

---

## 5. Output Structure

Binaries are copied to `packages/anaki_<driver>/native_libs/`:

```
packages/
├── anaki_sqlite/native_libs/
│   ├── libanaki_sqlite-darwin-arm64.dylib
│   ├── libanaki_sqlite-darwin-x64.dylib
│   ├── libanaki_sqlite-linux-x64.so
│   └── anaki_sqlite-windows-x64.dll
├── anaki_postgres/native_libs/
│   └── ...
├── anaki_mysql/native_libs/
│   └── ...
└── anaki_mssql/native_libs/
    └── ...
```

---

## 6. Troubleshooting

### 6.1 "rustup: command not found"

Rust was installed via Homebrew, not via rustup:

```bash
# Uninstall from Homebrew
brew uninstall rust

# Install via rustup
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh

# Restart terminal
```

### 6.2 "error: linker not found"

Zig is not installed or not in PATH:

```bash
brew install zig
```

### 6.3 "target not found"

Missing target in rustup:

```bash
rustup target add x86_64-unknown-linux-gnu
```

### 6.4 Build fails for Windows

The Windows target uses GNU toolchain. If there are problems:

```bash
# Check if target is installed
rustup target list --installed | grep windows

# Reinstall if necessary
rustup target remove x86_64-pc-windows-gnu
rustup target add x86_64-pc-windows-gnu
```

### 6.5 Binary not found after build

The Rust crate is called `anaki_native`, so the output is `libanaki_native.{ext}`. The script renames it to `libanaki_<driver>-<platform>.{ext}`.

If the binary is not found, check:
```bash
ls -la rust/target/*/release/*.{dylib,so,dll} 2>/dev/null
```

---

## 7. Publishing to pub.dev

After compiling all binaries:

```bash
# 1. Verify all binaries exist
./scripts/build_release.sh

# 2. Update version in pubspec.yaml files
# packages/anaki_orm/pubspec.yaml
# packages/anaki_sqlite/pubspec.yaml
# etc.

# 3. Dry-run to verify
cd packages/anaki_sqlite
dart pub publish --dry-run

# 4. Publish
dart pub publish
```

**Publishing order:**
1. `anaki_orm` (core, no native dependencies)
2. `anaki_sqlite`
3. `anaki_postgres`
4. `anaki_mysql`
5. `anaki_mssql`

---

## 8. References

- [Architecture](./architecture.md)
- [Drivers Guide](./drivers.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
