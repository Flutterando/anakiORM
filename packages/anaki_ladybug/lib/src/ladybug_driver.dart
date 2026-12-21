import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:anaki_orm/anaki_orm.dart';
import 'package:ffi/ffi.dart';

import 'bindings.dart';
import 'ladybug_driver_base.dart';
import 'ladybug_wire.dart';

/// FFI driver for LadybugDB.
///
/// The engine runs inside the process: there is no server and no network.
/// The Cypher text goes through the shared `anaki_query`/`anaki_execute`
/// exports as is, with the named parameters as a JSON object.
///
/// One database per process: the native library holds a single open
/// database, so opening a second driver closes the one that was open. The
/// driver that lost its database refuses further calls with a
/// [ConnectionException] instead of reaching the other one's data.
class LadybugDriver implements LadybugDriverBase {
  /// The driver whose database is the one currently open, as far as this
  /// isolate knows. The limit itself is per process: a driver opened from
  /// another isolate also replaces this one, without this field noticing.
  static LadybugDriver? _active;

  final String _path;
  final bool _readOnly;
  final int? _bufferPoolSize;
  final int? _maxThreads;
  final int? _maxDbSize;
  final bool? _compression;
  final bool? _autoCheckpoint;
  final int? _checkpointThreshold;
  final Duration? _queryTimeout;

  late final AnakiLadybugBindings _bindings;
  bool _loaded = false;

  /// Creates a driver for the database file at [path].
  ///
  /// The file is created when it does not exist, together with a `.wal`
  /// file next to it while the database is open; the directory must already
  /// exist. With [readOnly] nothing is created and writes are refused, and
  /// the file must exist.
  ///
  /// [bufferPoolSize] is the engine's page cache, in bytes. Left out, the
  /// engine takes a large share of the machine's memory, which is rarely
  /// what an application embedding it wants: set it (256 MiB is plenty for
  /// small and medium graphs).
  ///
  /// [maxThreads] caps the threads one statement may use (default: every
  /// core). [maxDbSize] is the address space reserved for the database, in
  /// bytes; lower it on systems with a small virtual address space.
  ///
  /// [queryTimeout] interrupts a statement that runs longer. The engine
  /// checks it between units of work, so expect it to fire late on short
  /// limits (a 50 ms limit can take over a second).
  ///
  /// [compression], [autoCheckpoint] and [checkpointThreshold] (bytes of
  /// write-ahead log that trigger a checkpoint) keep the engine defaults
  /// when left out.
  LadybugDriver({
    required String path,
    bool readOnly = false,
    int? bufferPoolSize,
    int? maxThreads,
    int? maxDbSize,
    bool? compression,
    bool? autoCheckpoint,
    int? checkpointThreshold,
    Duration? queryTimeout,
  })  : _path = path,
        _readOnly = readOnly,
        _bufferPoolSize = bufferPoolSize,
        _maxThreads = maxThreads,
        _maxDbSize = maxDbSize,
        _compression = compression,
        _autoCheckpoint = autoCheckpoint,
        _checkpointThreshold = checkpointThreshold,
        _queryTimeout = queryTimeout;

  /// Creates a driver for a database that lives in memory and is gone when
  /// it is closed. Handy for tests. See [LadybugDriver.new] for the options.
  LadybugDriver.memory({
    int? bufferPoolSize,
    int? maxThreads,
    int? maxDbSize,
    bool? compression,
    Duration? queryTimeout,
  })  : _path = ':memory:',
        _readOnly = false,
        _bufferPoolSize = bufferPoolSize,
        _maxThreads = maxThreads,
        _maxDbSize = maxDbSize,
        _compression = compression,
        _autoCheckpoint = null,
        _checkpointThreshold = null,
        _queryTimeout = queryTimeout;

  void _ensureLoaded() {
    if (_loaded) return;
    if (!Platform.isMacOS && !Platform.isLinux) {
      throw ConnectionException(
        'Unsupported platform: ${Platform.operatingSystem}',
        details:
            'AnakiORM Ladybug ships native libraries for macOS and Linux '
            '(arm64 and x64). Windows is not supported yet.',
      );
    }
    // Prefer an explicit library handle: every anaki driver dylib exports the
    // same 10 symbols, and the @Native asset binding falls back to a
    // process-wide dlsym when the asset isn't bundled. With two drivers
    // loaded, that resolves into whichever dylib loaded first. An explicit
    // DynamicLibrary lookup is scoped to this driver's own file. Native
    // assets remain the fallback for bundled builds (`dart build`/
    // `flutter build`) where the file isn't on disk.
    try {
      _bindings = AnakiLadybugBindings.fromLibrary(_loadLibrary());
    } catch (_) {
      _bindings = AnakiLadybugBindings.fromNativeAssets();
    }
    _loaded = true;
  }

  static bool _isArm64() {
    // dart:io doesn't expose arch directly; use uname.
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
      final libUri = Uri.parse('package:anaki_ladybug/anaki_ladybug.dart');
      final resolved = Isolate.resolvePackageUriSync(libUri);
      if (resolved != null) {
        // resolved points to lib/anaki_ladybug.dart: go up to package root
        final pkgRoot = resolved.resolve('../');
        packageNativeLibsDir = pkgRoot.resolve('native_libs/').toFilePath();
      }
    } catch (_) {}

    final String libName;
    final String platformLibName;
    if (Platform.isMacOS) {
      libName = 'libanaki_ladybug.dylib';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_ladybug-darwin-$arch.dylib';
    } else if (Platform.isLinux) {
      libName = 'libanaki_ladybug.so';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_ladybug-linux-$arch.so';
    } else {
      // _ensureLoaded has already refused every other platform.
      throw StateError('Unsupported platform: ${Platform.operatingSystem}');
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
      'packages/anaki_ladybug/native_libs/$platformLibName',
      'packages/anaki_ladybug/native_libs/$libName',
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
      'Ladybug database is not open',
      details:
          'Either this driver was never opened or was closed, or another '
          'Ladybug database was opened in this process, which closes the '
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
      if (_bufferPoolSize != null) 'buffer_pool_size': _bufferPoolSize,
      if (_maxThreads != null) 'max_num_threads': _maxThreads,
      if (_maxDbSize != null) 'max_db_size': _maxDbSize,
      if (_compression != null) 'enable_compression': _compression,
      if (_autoCheckpoint != null) 'auto_checkpoint': _autoCheckpoint,
      if (_checkpointThreshold != null)
        'checkpoint_threshold': _checkpointThreshold,
      if (_queryTimeout != null) 'query_timeout_ms': _queryTimeout.inMilliseconds,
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
  Future<void> rawExecute(String cypher, Map<String, dynamic> params) async {
    _ensureActive();
    final sqlPtr = cypher.toNativeUtf8();
    final paramsPtr = jsonEncode(params).toNativeUtf8();

    try {
      final result = _callFfi(_bindings.execute(sqlPtr, paramsPtr));
      checkWireError(_parseResponse(result), cypher: cypher);
    } finally {
      calloc.free(sqlPtr);
      calloc.free(paramsPtr);
    }
  }

  @override
  Future<void> rawExecuteBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  ) async {
    _ensureActive();
    final sqlPtr = cypher.toNativeUtf8();
    final paramsListPtr = jsonEncode(paramsList).toNativeUtf8();

    try {
      final result = _callFfi(_bindings.executeBatch(sqlPtr, paramsListPtr));
      checkWireError(_parseResponse(result), cypher: cypher);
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
