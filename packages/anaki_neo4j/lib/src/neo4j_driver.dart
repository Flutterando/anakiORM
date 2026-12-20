import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:anaki_orm/anaki_orm.dart';
import 'package:ffi/ffi.dart';

import 'bindings.dart';
import 'neo4j_driver_base.dart';
import 'neo4j_wire.dart';

/// FFI driver for Neo4j.
///
/// Communicates with the native Rust connector over Bolt. The Cypher text
/// goes through the shared `anaki_query`/`anaki_execute` exports as is, with
/// the named parameters as a JSON object.
class Neo4jDriver implements Neo4jDriverBase {
  final String? _uri;
  final String _host;
  final int _port;
  final String? _username;
  final String? _password;
  final String? _database;
  final bool _tls;
  final bool _tlsSkipVerify;
  final Duration _connectTimeout;
  final Duration? _responseTimeout;
  final int? _fetchSize;
  final PoolConfig _poolConfig;

  late final AnakiNeo4jBindings _bindings;
  bool _loaded = false;

  /// Creates a driver for a single Neo4j instance at [host]:[port].
  ///
  /// [database] defaults to the server's default database. [tls] encrypts
  /// the connection (`bolt+s`); add [tlsSkipVerify] for a self-signed
  /// certificate (`bolt+ssc`).
  ///
  /// [connectTimeout] bounds the TCP connect, the TLS handshake and the
  /// login. [responseTimeout] is the longest the server may stay silent
  /// while a statement runs; it is effectively unlimited when omitted.
  /// [fetchSize] is how many rows are pulled from the server per round trip
  /// (default 200).
  Neo4jDriver({
    required String host,
    int port = 7687,
    String? username,
    String? password,
    String? database,
    bool tls = false,
    bool tlsSkipVerify = false,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration? responseTimeout,
    int? fetchSize,
    PoolConfig poolConfig = const PoolConfig(),
  })  : _uri = null,
        _host = host,
        _port = port,
        _username = username,
        _password = password,
        _database = database,
        _tls = tls,
        _tlsSkipVerify = tlsSkipVerify,
        _connectTimeout = connectTimeout,
        _responseTimeout = responseTimeout,
        _fetchSize = fetchSize,
        _poolConfig = poolConfig;

  /// Creates a driver from a Bolt URI: `bolt://host:7687`, `bolt+s://`
  /// (TLS) or `bolt+ssc://` (TLS without certificate verification).
  ///
  /// A routed `neo4j://` URI is passed to the underlying driver as is, but
  /// cluster routing is not covered by this package's tests.
  Neo4jDriver.uri(
    String uri, {
    String? username,
    String? password,
    String? database,
    bool tlsSkipVerify = false,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration? responseTimeout,
    int? fetchSize,
    PoolConfig poolConfig = const PoolConfig(),
  })  : _uri = uri,
        _host = 'localhost',
        _port = 7687,
        _username = username,
        _password = password,
        _database = database,
        _tls = false,
        _tlsSkipVerify = tlsSkipVerify,
        _connectTimeout = connectTimeout,
        _responseTimeout = responseTimeout,
        _fetchSize = fetchSize,
        _poolConfig = poolConfig;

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
      _bindings = AnakiNeo4jBindings.fromLibrary(_loadLibrary());
    } catch (_) {
      _bindings = AnakiNeo4jBindings.fromNativeAssets();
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
      final libUri = Uri.parse('package:anaki_neo4j/anaki_neo4j.dart');
      final resolved = Isolate.resolvePackageUriSync(libUri);
      if (resolved != null) {
        // resolved points to lib/anaki_neo4j.dart: go up to package root
        final pkgRoot = resolved.resolve('../');
        packageNativeLibsDir = pkgRoot.resolve('native_libs/').toFilePath();
      }
    } catch (_) {}

    final String libName;
    final String platformLibName;
    if (Platform.isMacOS) {
      libName = 'libanaki_neo4j.dylib';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_neo4j-darwin-$arch.dylib';
    } else if (Platform.isLinux) {
      libName = 'libanaki_neo4j.so';
      final arch = _isArm64() ? 'arm64' : 'x64';
      platformLibName = 'libanaki_neo4j-linux-$arch.so';
    } else if (Platform.isWindows) {
      libName = 'anaki_neo4j.dll';
      platformLibName = 'anaki_neo4j-windows-x64.dll';
    } else {
      throw const ConnectionException(
        'Unsupported platform',
        details: 'AnakiORM Neo4j supports macOS, Linux, and Windows.',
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
      'packages/anaki_neo4j/native_libs/$platformLibName',
      'packages/anaki_neo4j/native_libs/$libName',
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
      if (_uri != null) 'uri': _uri,
      if (_uri == null) ...{
        'host': _host,
        'port': _port,
        'tls': _tls,
      },
      'tls_skip_verify': _tlsSkipVerify,
      if (_username != null) 'username': _username,
      if (_password != null) 'password': _password,
      if (_database != null) 'database': _database,
      'max_connections': _poolConfig.maxConnections,
      'connect_timeout_ms': _connectTimeout.inMilliseconds,
      if (_responseTimeout != null)
        'response_timeout_ms': _responseTimeout.inMilliseconds,
      if (_fetchSize != null) 'fetch_size': _fetchSize,
    });

    final configPtr = config.toNativeUtf8();
    try {
      final result = _callFfi(_bindings.open(configPtr));
      checkWireError(_parseResponse(result));
    } finally {
      calloc.free(configPtr);
    }
  }

  @override
  Future<void> rawClose() async {
    if (!_loaded) return;
    final result = _callFfi(_bindings.close());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<bool> rawPing() async {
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
    final result = _callFfi(_bindings.beginTransaction());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<void> rawCommit() async {
    final result = _callFfi(_bindings.commit());
    checkWireError(_parseResponse(result));
  }

  @override
  Future<void> rawRollback() async {
    final result = _callFfi(_bindings.rollback());
    checkWireError(_parseResponse(result));
  }
}
