import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final packageName = input.packageName;
    final os = input.config.code.targetOS;
    final arch = input.config.code.targetArchitecture;

    // macOS and Linux only, on arm64/x64: the engine has no prebuilt library
    // this package can link for Windows yet. On any other target (Windows,
    // Android, iOS, other archs) the hook registers NO asset and returns
    // instead of throwing, so an app that depends on this package can still
    // build there: the FFI symbols are resolved lazily at call time and must
    // simply never be called (the driver refuses to open with a clear error).
    final osStr = switch (os) {
      OS.macOS => 'darwin',
      OS.linux => 'linux',
      _ => null,
    };
    final archStr = switch (arch) {
      Architecture.arm64 => 'arm64',
      Architecture.x64 => 'x64',
      _ => null,
    };
    if (osStr == null || archStr == null) return;

    final ext = os == OS.macOS ? 'dylib' : 'so';
    final libName = 'libanaki_ladybug-$osStr-$archStr.$ext';

    final nativeLibPath = input.packageRoot.resolve('native_libs/$libName');
    final file = File.fromUri(nativeLibPath);

    if (!file.existsSync()) {
      throw FileSystemException(
        'Native library not found: $libName. '
        'Run scripts/build_native.sh ladybug to build it.',
        nativeLibPath.toFilePath(),
      );
    }

    // Copy to output directory
    final outputFileName = 'libanaki_ladybug.$ext';
    // outputDirectory (NOT outputDirectoryShared): it is unique per build
    // config, so each architecture of a universal macOS build gets its own
    // copy. The shared directory made both arm64/x64 slices point to the
    // same file (last write wins), breaking lipo with duplicate archs.
    final outputFile = File.fromUri(
      input.outputDirectory.resolve(outputFileName),
    );
    await file.copy(outputFile.path);

    // Register the code asset
    output.assets.code.add(
      CodeAsset(
        package: packageName,
        name: '$packageName.dart',
        file: outputFile.uri,
        linkMode: DynamicLoadingBundled(),
      ),
    );
  });
}
