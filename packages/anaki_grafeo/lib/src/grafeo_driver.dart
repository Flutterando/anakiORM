import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:anaki_orm/anaki_orm.dart';
import 'package:ffi/ffi.dart';

import 'bindings.dart';
import 'grafeo_driver_base.dart';
import 'grafeo_wire.dart';

/// FFI driver for Grafeo.
///
/// The engine runs inside the process: there is no server and no network.
/// The Cypher text goes through the shared `anaki_query`/`anaki_execute`
/// exports as is, with the named parameters as a JSON object.
///
/// One database per process: the native library holds a single open
/// database, so opening a second driver closes the one that was open. The
/// driver that lost its database refuses further calls with a
/// [ConnectionException] instead of reaching the other one's data.
class GrafeoDriver implements GrafeoDriverBase {
  /// The driver whose database is the one currently open, as far as this
  /// isolate knows. The limit itself is per process: a driver opened from
  /// another isolate also replaces this one, without this field noticing.
  static GrafeoDriver? _active;

  final String _path;
  final bool _readOnly;
  final int? _memoryLimit;
  final Duration? _queryTimeout;
  final bool _syncOnCommit;

  late final AnakiGrafeoBindings _bindings;
  bool _loaded = false;

  /// Creates a driver for the database file at [path].
  ///
  /// The file is created when it does not exist, along with any missing
  /// folder on the way to it. The name is free; `.grafeo` is the engine's
  /// convention. While the database is open a `<file>.wal` folder sits next
  /// to it and is gone after a clean close.
  ///
  /// With [readOnly] nothing is created, writes are refused and the file
  /// must exist. Several processes can read one file at the same time; a
  /// process that writes needs the file to itself.
  ///
  /// [memoryLimit] is what the database may hold in memory, in bytes. Left
  /// out, the engine allows itself three quarters of the machine's memory,
  /// which is a ceiling and not what it takes up front. A write that would
  /// pass the limit is refused as a whole.
  ///
  /// [queryTimeout] cancels a statement that runs longer. Left out, the
  /// engine's limit of 30 seconds applies; [Duration.zero] lifts it.
  ///
  /// [syncOnCommit] forces every commit to disk, which is slower. Left off,
  /// the engine does it at a commit when 100 ms have passed since the last
  /// time or 1000 records were written: a commit survives the process
  /// dying, and a power cut can cost the most recent ones.
  GrafeoDriver({
    required String path,
    bool readOnly = false,
    int? memoryLimit,
    Duration? queryTimeout,
    bool syncOnCommit = false,
  })  : _path = path,
        _readOnly = readOnly,
        _memoryLimit = memoryLimit,
        _queryTimeout = queryTimeout,
        _syncOnCommit = syncOnCommit;

  /// Creates a driver for a database that lives in memory and is gone when
  /// it is closed. Handy for tests. See [GrafeoDriver.new] for the options.
  GrafeoDriver.memory({int? memoryLimit, Duration? queryTimeout})
      : _path = ':memory:',
        _readOnly = false,
        _memoryLimit = memoryLimit,
        _queryTimeout = queryTimeout,
        _syncOnCommit = false;

  void _ensureLoaded() {
    if (_loaded) return;
    // Prefer an explicit library handle: every anaki driver dylib exports the
    // same 10 symbols, and the @Native asset binding falls back to a
    // process-wide dlsym when the asset isn't bundled. With two drivers
    // loaded, that resolves into whichever dylib loaded first. An explicit
    // DynamicLibrary lookup is scoped to this driver's own file. Native
    // assets remain the fallback for bundled builds (`dart build`/
    // `flutter build`) where the file isn't on disk.
    try {
      _bindings = AnakiGrafeoBindings.fromLibrary(_loadLibrary());
    } catch (_) {
      _bindings = AnakiGrafeoBindings.fromNativeAssets();
    }
    _loaded = true;
  }

  static bool _isArm64() {
    // dart:io doesn't expose arch directly; use uname on unix, assume x64 on windows
    if (Platform.isWindows) return false;
    try {
      final result = Process.runSync('uname', ['-m']);
      final arch = (result.stdout as String).trim();
      return arch == 'arm64' || arch == 'aarch64';
    } catch (_) {
      return false;
    }
  }

  DynamicLibrary _loadLibrary() {
    // Resolve the package's own directory for native_libs lookup
    String? packageNativeLibsDir;
    try {
      final libUri = Uri.parse('package:anaki_grafeo/anaki_grafeo.dart');
      final resolved = Isolate.resolvePackageUriSync(libUri);
      if (resolved != null) {
        // resolved points to lib/anaki_grafeo.dart: go up to package root
        final pkgRoot = resolved.resolve('../');
        packageNativeLibsDir = pkgRoot.resolve('native_libs/').toFilePath();
      }
    } catch (_) {}

    final String libName;
    final String platformLibName;
    if (Platform.isMacOS) {
      libName = 'libanaki_grafeo.dylib';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_grafeo-darwin-$arch.dylib';
    } else if (Platform.isLinux) {
      libName = 'libanaki_grafeo.so';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_grafeo-linux-$arch.so';
    } else if (Platform.isWindows) {
      libName = 'anaki_grafeo.dll';
      platformLibName = 'anaki_grafeo-windows-x64.dll';
    } else {
      throw const ConnectionException(
        'Unsupported platform',
        details: 'AnakiORM Grafeo supports macOS, Linux, and Windows.',
      );
    }

    // Try loading from multiple locations
    final searchPaths = [
      // Next to the executable (generic name)
      '${File(Platform.resolvedExecutable).parent.path}/$libName',
      // Current directory
      libName,
      // native_libs directory, platform-specific name (from build script)
      'native_libs/$platformLibName',
      // native_libs directory, generic name
      'native_libs/$libName',
      // Package native_libs (monorepo development)
      'packages/anaki_grafeo/native_libs/$platformLibName',
      'packages/anaki_grafeo/native_libs/$libName',
      // Resolved package path (works for path: dependencies)
      if (packageNativeLibsDir != null) '$packageNativeLibsDir$platformLibName',
      if (packageNativeLibsDir != null) '$packageNativeLibsDir$libName',
    ];

    for (final path in searchPaths) {
      try {
        return DynamicLibrary.open(path);
      } catch (_) {
        continue;
      }
    }

    // Try system default
    try {
      return DynamicLibrary.open(libName);
    } catch (_) {
      throw ConnectionException(
        'Failed to load native library: $libName',
        details:
            'Searched in: ${searchPaths.join(', ')}. '
            'Make sure the native library is built and available.',
      );
    }
  }

  void _ensureActive() {
    if (identical(_active, this)) return;
    throw const ConnectionException(
      'Grafeo database is not open',
      details:
          'Either this driver was never opened or was closed, or another '
          'Grafeo database was opened in this process, which closes the '
          'previous one: a process holds a single open database.',
    );
  }

  String _callFfi(Pointer<Utf8> resultPtr) {
    final resultStr = resultPtr.toDartString();
    _bindings.freeString(resultPtr);
    return resultStr;
  }

  Map<String, dynamic> _parseResponse(String json) {
    return jsonDecode(json) as Map<String, dynamic>;
  }

  @override
  Future<void> rawOpen() async {
    _ensureLoaded();

    final config = jsonEncode({
      'path': _path,
      'read_only': _readOnly,
      if (_memoryLimit != null) 'memory_limit': _memoryLimit,
      if (_queryTimeout != null) 'query_timeout_ms': _queryTimeout.inMilliseconds,
      if (_syncOnCommit) 'sync_on_commit': true,
    });

    // The native side closes whatever was open before it tries the new
    // database, so from here on no driver owns one until this open succeeds.
    _active = null;
    final configPtr = config.toNativeUtf8();
    try {
      final result = _callFfi(_bindings.open(configPtr));
      checkWireError(_parseResponse(result));
      _active = this;
    } finally {
      calloc.free(configPtr);
    }
  }

  @override
  Future<void> rawClose() async {
    // Closing a driver that holds no database is a no-op: it must not close
    // the database another driver opened in the meantime.
    if (!identical(_active, this)) return;
    _active = null;
    final result = _callFfi(_bindings.close());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<bool> rawPing() async {
    _ensureActive();
    final result = _callFfi(_bindings.ping());
    final response = _parseResponse(result);
    checkWireError(response);
    final ok = response['ok'] as Map<String, dynamic>;
    return ok['success'] as bool;
  }

  @override
  Future<List<Map<String, dynamic>>> rawQuery(
    String cypher,
    Map<String, dynamic> params,
  ) async {
    _ensureActive();
    final sqlPtr = cypher.toNativeUtf8();
    final paramsPtr = jsonEncode(params).toNativeUtf8();

    try {
      final result = _callFfi(_bindings.query(sqlPtr, paramsPtr));
      final response = _parseResponse(result);
      checkWireError(response, cypher: cypher);

      final ok = response['ok'] as Map<String, dynamic>;
      final rows = ok['rows'] as List<dynamic>;
      return rows.map((r) => Map<String, dynamic>.from(r as Map)).toList();
    } finally {
      calloc.free(sqlPtr);
      calloc.free(paramsPtr);
    }
  }

  @override
  Future<int> rawExecute(String cypher, Map<String, dynamic> params) async {
    _ensureActive();
    final sqlPtr = cypher.toNativeUtf8();
    final paramsPtr = jsonEncode(params).toNativeUtf8();

    try {
      final result = _callFfi(_bindings.execute(sqlPtr, paramsPtr));
      final response = _parseResponse(result);
      checkWireError(response, cypher: cypher);

      final ok = response['ok'] as Map<String, dynamic>;
      return ok['rows_affected'] as int;
    } finally {
      calloc.free(sqlPtr);
      calloc.free(paramsPtr);
    }
  }

  @override
  Future<int> rawExecuteBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  ) async {
    _ensureActive();
    final sqlPtr = cypher.toNativeUtf8();
    final paramsListPtr = jsonEncode(paramsList).toNativeUtf8();

    try {
      final result = _callFfi(_bindings.executeBatch(sqlPtr, paramsListPtr));
      final response = _parseResponse(result);
      checkWireError(response, cypher: cypher);

      final ok = response['ok'] as Map<String, dynamic>;
      return ok['rows_affected'] as int;
    } finally {
      calloc.free(sqlPtr);
      calloc.free(paramsListPtr);
    }
  }

  @override
  Future<void> rawBeginTransaction() async {
    _ensureActive();
    final result = _callFfi(_bindings.beginTransaction());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<void> rawCommit() async {
    _ensureActive();
    final result = _callFfi(_bindings.commit());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<void> rawRollback() async {
    _ensureActive();
    final result = _callFfi(_bindings.rollback());
    checkWireError(_parseResponse(result));
  }
}
