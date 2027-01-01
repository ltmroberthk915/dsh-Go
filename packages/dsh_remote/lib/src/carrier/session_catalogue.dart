part of 'tunnel_carrier.dart';

const _cataloguePageBytes = 64 * 1024;
const _catalogueLimit = 8 * 1024 * 1024;
final _catalogueId = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

bool _useCatalogue(RemoteHostSession session, String endpoint, JsonMap args) => switch (endpoint) {
  'session/list' =>
    session.capabilities.contains('remote.session.list.gzip.v1') &&
        args.length == 1 &&
        asMap(args['_request'])?.isEmpty == true,
  'pluginManager/listBundles' => session.capabilities.contains('remote.plugin.list.gzip.v1') && args.isEmpty,
  _ => false,
};

// Each page is one complete RPC so a health check can go between pages.
// Never carry a cursor into another connection, even to the same Host.
extension _SessionCatalogue on RemoteTunnelCarrier {
  Future<Object?> _readCatalogue(
    RemoteHostSession session,
    JsonMap request,
    CatalogueDeadline deadline,
  ) async {
    final clock = deadline.clock;
    void checkConnection() {
      if (_closed || _session != session || session.isClosed) {
        throw const RemoteRpcException('TRANSPORT_CLOSED', 'The directory connection ended.', isLocal: true);
      }
    }

    Future<Object?> read([String? id, int? index]) async {
      checkConnection();
      final Object? response;
      try {
        response = await session.rpc.call('harness.remote.call', {
          ...request,
          'goCatalogue': {'version': 1, 'id': ?id, 'index': ?index},
        }, timeout: deadline.remaining(clock.elapsed));
      } on RemoteRpcException catch (error) {
        // A continuation is bounded by the page format. Never replay the
        // entire listing through the legacy path after accepting a page.
        if (id != null && error.code == 'RESPONSE_TOO_LARGE') {
          throw const DshProtocolException('Oversized remote catalogue continuation');
        }
        rethrow;
      }
      checkConnection();
      deadline.remaining(clock.elapsed);
      return response;
    }

    final first = await read();
    final envelope = asMapOrEmpty(first);
    final value = asMap(envelope['value']);
    // Small or unprofitable reads use the regular response even on a new Host.
    if (envelope['ok'] != true || value == null || !value.containsKey('goCatalogue')) return first;
    var page = asMapOrEmpty(value['goCatalogue']);
    final id = page['id'];
    final size = page['size'];
    final bytes = page['bytes'];
    if (id is! String ||
        id.length != 36 ||
        !_catalogueId.hasMatch(id) ||
        size is! int ||
        size <= 0 ||
        size > _catalogueLimit ||
        bytes is! int ||
        bytes <= 0 ||
        bytes > _catalogueLimit) {
      throw const DshProtocolException('Invalid compressed catalogue descriptor');
    }
    final count = (bytes + _cataloguePageBytes - 1) ~/ _cataloguePageBytes;
    final compressed = BytesBuilder(copy: false);
    for (var index = 0; index < count; index++) {
      if (index > 0) {
        final next = await read(id, index);
        final reply = asMapOrEmpty(next);
        if (reply['ok'] != true) return next;
        page = asMapOrEmpty(asMapOrEmpty(reply['value'])['goCatalogue']);
      }
      final data = page['data'];
      final length = index + 1 == count ? bytes - index * _cataloguePageBytes : _cataloguePageBytes;
      if (page['version'] != 1 ||
          page['id'] != id ||
          page['index'] != index ||
          page['count'] != count ||
          page['size'] != size ||
          page['bytes'] != bytes ||
          data is! String ||
          !isCanonicalStandardBase64(data, length)) {
        throw const DshProtocolException('Invalid compressed catalogue page');
      }
      compressed.add(base64Decode(data));
      deadline.acceptPage(clock.elapsed);
    }
    final decodeBudget = deadline.remaining(clock.elapsed);
    final decoded = await _decodeCatalogue(compressed.takeBytes(), size)
        .timeout(decodeBudget, onTimeout: () => throw CatalogueDeadline.expired);
    deadline.remaining(clock.elapsed);
    final bundles = request['endpoint'] == 'pluginManager/listBundles';
    if (bundles ? decoded is! List : asMap(decoded)?['items'] is! List) {
      throw const DshProtocolException('Invalid remote catalogue');
    }
    checkConnection();
    return {'ok': true, 'value': decoded};
  }
}

// Keep only bytes and the declared length in the isolate's closure.
Future<Object?> _decodeCatalogue(Uint8List bytes, int size) =>
    Isolate.run(() => _inflateCatalogue(bytes, size), debugName: 'dsh-catalogue');

Object? _inflateCatalogue(Uint8List bytes, int size) {
  if (bytes.length < 18 ||
      bytes[0] != 0x1f ||
      bytes[1] != 0x8b ||
      ByteData.sublistView(bytes).getUint32(bytes.length - 4, Endian.little) != size) {
    throw const DshProtocolException('Invalid gzip catalogue');
  }
  try {
    final output = _CatalogueOutput(size);
    final sink = gzip.decoder.startChunkedConversion(output);
    // Feeding the inflater incrementally also bounds the work done before
    // an advertised-length violation can be observed.
    for (var offset = 0; offset < bytes.length; offset += 4096) {
      final end = offset + 4096;
      sink.add(Uint8List.sublistView(bytes, offset, end < bytes.length ? end : bytes.length));
    }
    sink.close();
    if (output.buffer.length != size) throw const DshProtocolException('Catalogue length mismatch');
    return jsonDecode(utf8.decode(output.buffer.takeBytes()));
  } on FormatException {
    throw const DshProtocolException('Corrupt remote catalogue');
  }
}

final class _CatalogueOutput implements Sink<List<int>> {
  _CatalogueOutput(this.limit);
  final int limit;
  final buffer = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (data.length > limit - buffer.length) {
      throw const DshProtocolException('Inflated catalogue exceeds declared size');
    }
    buffer.add(data);
  }

  @override
  void close() {}
}
