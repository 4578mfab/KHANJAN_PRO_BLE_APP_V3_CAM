import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import '../models/app_settings.dart';
import '../models/relay_config.dart';

class MqttService {
  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updatesSubscription;
  AppSettings? _settings;
  Future<void>? _connectInProgress;
  int _generation = 0;

  final _connectionController = StreamController<bool>.broadcast();
  final _temperatureController = StreamController<String>.broadcast();
  final _relayStateController = StreamController<Map<String, bool>>.broadcast();
  final _espStatusController = StreamController<bool>.broadcast();

  Stream<bool> get connectionStream => _connectionController.stream;
  Stream<String> get temperatureStream => _temperatureController.stream;
  Stream<Map<String, bool>> get relayStateStream => _relayStateController.stream;
  Stream<bool> get espStatusStream => _espStatusController.stream;

  bool get isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  String _webSocketServerAddress(String broker, String mode) {
    var host = broker.trim();
    host = host.replaceFirst(
      RegExp(r'^(?:mqtts?|wss?|https?)://', caseSensitive: false),
      '',
    );
    host = host.split('/').first;
    host = host.replaceFirst(RegExp(r':\d+$'), '');
    final scheme = mode == 'wss' ? 'wss' : 'ws';
    return '$scheme://$host/mqtt';
  }

  bool _isBadIp(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return true;

    final a = int.tryParse(parts[0]) ?? 0;
    final b = int.tryParse(parts[1]) ?? 0;

    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    if (a == 127) return true;
    if (a == 0 || a >= 224) return true;

    return false;
  }

  bool _isCertificateForDomain(X509Certificate cert, String expectedDomain) {
    final domain = expectedDomain.trim().toLowerCase();
    if (domain.isEmpty) return false;

    final subject = cert.subject.toLowerCase();
    if (subject.contains(domain)) return true;

    try {
      if (cert.pem.toLowerCase().contains(domain)) return true;
    } catch (_) {}

    return false;
  }

  /// Resolve the home broker through normal DNS, then HTTPS DNS providers.
  Future<String?> _queryDoH(
    String domain,
    String dohHost,
    String path,
    List<String> diagnostics,
  ) async {
    final ioClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    final client = IOClient(ioClient);
    try {
      // Use the provider hostname in the URL to preserve TLS SNI.
      final uri = Uri.https(dohHost, path, {'name': domain, 'type': 'A'});
      final response = await client.get(uri, headers: {
        'Accept': 'application/dns-json',
      }).timeout(const Duration(seconds: 7));

      if (response.statusCode != 200) {
        diagnostics.add(dohHost + ': HTTP ' + response.statusCode.toString());
        return null;
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        diagnostics.add(dohHost + ': پاسخ DNS نامعتبر');
        return null;
      }
      final dnsStatus = decoded['Status'];
      if (dnsStatus != null && dnsStatus != 0) {
        diagnostics.add(dohHost + ': DNS status ' + dnsStatus.toString());
        return null;
      }

      final answers = decoded['Answer'] as List<dynamic>?;
      if (answers == null || answers.isEmpty) {
        diagnostics.add(dohHost + ': رکورد A برنگرداند');
        return null;
      }

      for (final answer in answers) {
        if (answer is! Map) continue;
        if (answer['type'] != 1) continue;
        final ip = answer['data']?.toString();
        if (ip != null &&
            !_isBadIp(ip) &&
            InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv4) {
          return ip;
        }
      }
      diagnostics.add(dohHost + ': فقط IP نامعتبر یا خصوصی برگرداند');
    } on TimeoutException {
      diagnostics.add(dohHost + ': مهلت پاسخ تمام شد');
    } on SocketException catch (e) {
      diagnostics.add(dohHost + ': خطای شبکه ' + e.message);
    } catch (e) {
      diagnostics.add(dohHost + ': ' + e.runtimeType.toString());
    } finally {
      client.close();
    }
    return null;
  }

  /// Query public DNS-over-HTTPS by fixed provider IP.
  /// Certificate bypass is limited to these four DNS-provider IPs only;
  /// it is never used for the MQTT broker connection.
  Future<String?> _queryDoHByIp(
    String domain,
    String dohIp,
    String path,
    String dohHost,
    List<String> diagnostics,
  ) async {
    const allowedDohIps = {'1.1.1.1', '1.0.0.1', '8.8.8.8', '8.8.4.4'};
    if (!allowedDohIps.contains(dohIp)) return null;

    final ioClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..badCertificateCallback = (cert, host, port) =>
          allowedDohIps.contains(host);
    final client = IOClient(ioClient);
    try {
      final uri = Uri.https(dohIp, path, {'name': domain, 'type': 'A'});
      final response = await client.get(uri, headers: {
        'Accept': 'application/dns-json',
        'Host': dohHost,
      }).timeout(const Duration(seconds: 7));

      if (response.statusCode != 200) {
        diagnostics.add('$dohIp: HTTP ${response.statusCode}');
        return null;
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        diagnostics.add('$dohIp: پاسخ DNS نامعتبر');
        return null;
      }
      final dnsStatus = decoded['Status'];
      if (dnsStatus != null && dnsStatus != 0) {
        diagnostics.add('$dohIp: DNS status $dnsStatus');
        return null;
      }
      final answers = decoded['Answer'] as List<dynamic>?;
      if (answers == null || answers.isEmpty) {
        diagnostics.add('$dohIp: رکورد A برنگرداند');
        return null;
      }
      for (final answer in answers) {
        if (answer is! Map || answer['type'] != 1) continue;
        final ip = answer['data']?.toString();
        if (ip != null &&
            !_isBadIp(ip) &&
            InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv4) {
          return ip;
        }
      }
      diagnostics.add('$dohIp: IP عمومی معتبر برنگرداند');
    } on TimeoutException {
      diagnostics.add('$dohIp: مهلت پاسخ تمام شد');
    } on SocketException catch (e) {
      diagnostics.add('$dohIp: خطای شبکه ${e.message}');
    } catch (e) {
      diagnostics.add('$dohIp: ${e.runtimeType}');
    } finally {
      client.close();
    }
    return null;
  }

  Uint8List _buildDnsTcpQuery(String domain, int id) {
    final bytes = <int>[(id >> 8) & 0xff, id & 0xff, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
    for (final label in domain.split('.')) {
      final encoded = ascii.encode(label);
      if (encoded.isEmpty || encoded.length > 63) throw FormatException('نام دامنه نامعتبر است');
      bytes.add(encoded.length);
      bytes.addAll(encoded);
    }
    bytes.addAll([0, 0, 1, 0, 1]);
    final packet = Uint8List.fromList(bytes);
    final framed = Uint8List(packet.length + 2);
    framed[0] = (packet.length >> 8) & 0xff;
    framed[1] = packet.length & 0xff;
    framed.setRange(2, framed.length, packet);
    return framed;
  }

  int _skipDnsName(Uint8List data, int offset) {
    var pos = offset;
    while (pos < data.length) {
      final length = data[pos];
      if (length == 0) return pos + 1;
      if ((length & 0xc0) == 0xc0) return pos + 2;
      if ((length & 0xc0) != 0 || pos + 1 + length > data.length) throw const FormatException('DNS name invalid');
      pos += 1 + length;
    }
    throw const FormatException('DNS name incomplete');
  }

  String? _parseDnsAResponse(Uint8List data, int expectedId) {
    if (data.length < 12) return null;
    final id = (data[0] << 8) | data[1];
    final flags = (data[2] << 8) | data[3];
    if (id != expectedId || (flags & 0x8000) == 0 || (flags & 0x000f) != 0) return null;
    final questions = (data[4] << 8) | data[5];
    final answers = (data[6] << 8) | data[7];
    var offset = 12;
    for (var i = 0; i < questions; i++) {
      offset = _skipDnsName(data, offset);
      if (offset + 4 > data.length) return null;
      offset += 4;
    }
    for (var i = 0; i < answers; i++) {
      offset = _skipDnsName(data, offset);
      if (offset + 10 > data.length) return null;
      final type = (data[offset] << 8) | data[offset + 1];
      final recordClass = (data[offset + 2] << 8) | data[offset + 3];
      final length = (data[offset + 8] << 8) | data[offset + 9];
      offset += 10;
      if (offset + length > data.length) return null;
      if (type == 1 && recordClass == 1 && length == 4) {
        final ip = data[offset].toString() + '.' + data[offset + 1].toString() + '.' + data[offset + 2].toString() + '.' + data[offset + 3].toString();
        if (!_isBadIp(ip)) return ip;
      }
      offset += length;
    }
    return null;
  }

  Future<String?> _queryDnsOverTcp(String domain, String resolver, List<String> diagnostics) async {
    final id = DateTime.now().microsecondsSinceEpoch & 0xffff;
    Socket? socket;
    StreamSubscription<List<int>>? subscription;
    try {
      socket = await Socket.connect(resolver, 53, timeout: const Duration(seconds: 3));
      final completer = Completer<Uint8List?>();
      final received = <int>[];
      subscription = socket.listen((chunk) {
        received.addAll(chunk);
        if (received.length >= 2) {
          final size = (received[0] << 8) | received[1];
          if (size > 0 && received.length >= size + 2 && !completer.isCompleted) completer.complete(Uint8List.fromList(received.sublist(2, size + 2)));
        }
      }, onError: (Object error) { if (!completer.isCompleted) completer.complete(null); },
      onDone: () { if (!completer.isCompleted) completer.complete(null); });
      socket.add(_buildDnsTcpQuery(domain, id));
      final response = await completer.future.timeout(const Duration(seconds: 4), onTimeout: () => null);
      if (response == null) { diagnostics.add(resolver + ': DNS-TCP بدون پاسخ'); return null; }
      final ip = _parseDnsAResponse(response, id);
      if (ip != null) return ip;
      diagnostics.add(resolver + ': پاسخ DNS-TCP معتبر نبود یا رکورد A نداشت');
    } on SocketException catch (e) {
      diagnostics.add(resolver + ': پورت ۵۳/TCP در دسترس نبود (' + e.message + ')');
    } on TimeoutException {
      diagnostics.add(resolver + ': اتصال DNS-TCP مهلت داد');
    } catch (e) {
      diagnostics.add(resolver + ': ' + e.runtimeType.toString());
    } finally {
      await subscription?.cancel();
      socket?.destroy();
    }
    return null;
  }
  Future<String?> _resolveWithDoH(String domain) async {
    var normalizedDomain = domain.trim();
    if (normalizedDomain.endsWith('.')) {
      normalizedDomain = normalizedDomain.substring(0, normalizedDomain.length - 1);
    }
    if (normalizedDomain.isEmpty ||
        normalizedDomain.contains('/') ||
        normalizedDomain.contains(':') ||
        normalizedDomain.contains(' ')) {
      throw Exception('نام دامنه واردشده معتبر نیست');
    }

    final diagnostics = <String>[];
    try {
      final addresses = await InternetAddress.lookup(
        normalizedDomain,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(seconds: 5));
      for (final address in addresses) {
        if (address.type == InternetAddressType.IPv4 &&
            !_isBadIp(address.address)) {
          return address.address;
        }
      }
      diagnostics.add('DNS گوشی: پاسخ IPv4 عمومی نداشت');
    } on TimeoutException {
      diagnostics.add('DNS گوشی: مهلت پاسخ تمام شد');
    } on SocketException catch (e) {
      diagnostics.add('DNS گوشی: ${e.message}');
    } catch (e) {
      diagnostics.add('DNS گوشی: ${e.runtimeType}');
    }

    // IranCell compatibility fallback: try classic DNS over TCP/53 before HTTPS DoH.
    for (final resolver in ['1.1.1.1', '8.8.8.8', '9.9.9.9']) {
      final ip = await _queryDnsOverTcp(normalizedDomain, resolver, diagnostics);
      if (ip != null) return ip;
    }
    // Try fixed IP endpoints first for carriers that cannot resolve DoH hostnames.
    final ipProviders = [
      ['1.1.1.1', '/dns-query', 'cloudflare-dns.com'],
      ['1.0.0.1', '/dns-query', 'cloudflare-dns.com'],
      ['8.8.8.8', '/resolve', 'dns.google'],
      ['8.8.4.4', '/resolve', 'dns.google'],
    ];
    for (final provider in ipProviders) {
      final ip = await _queryDoHByIp(
        normalizedDomain, provider[0], provider[1], provider[2], diagnostics,
      );
      if (ip != null) return ip;
    }

    // Keep hostname-based DoH as a final, normally verified TLS fallback.
    final hostResults = await Future.wait([
      _queryDoH(normalizedDomain, 'cloudflare-dns.com', '/dns-query', diagnostics),
      _queryDoH(normalizedDomain, 'dns.google', '/resolve', diagnostics),
    ]);
    for (final ip in hostResults) {
      if (ip != null) return ip;
    }

    throw Exception(
      'DNS برقرار نشد. ' + diagnostics.join('؛ '),
    );
  }
  Future<void> connect(AppSettings settings) async {
    final pending = _connectInProgress;
    if (pending != null) {
      await pending;
      return;
    }
    final task = _connectInternal(settings);
    _connectInProgress = task;
    try {
      await task;
    } finally {
      if (identical(_connectInProgress, task)) _connectInProgress = null;
    }
  }

  Future<void> _connectInternal(AppSettings settings) async {
    await disconnect();
    final generation = _generation;
    _settings = settings;

    final clientId = settings.clientId.trim().isEmpty
        ? 'khanjan_${DateTime.now().millisecondsSinceEpoch}'
        : settings.clientId.trim();

    final broker = settings.broker.trim();
    final port = settings.port == 0 ? 1883 : settings.port;

    final mode = settings.connectionMode;
    final useWs = mode == 'ws' ||
        mode == 'wss' ||
        (mode != 'tls' && mode != 'tcp' && settings.useWebSocket);

    final serverAddress =
        useWs ? _webSocketServerAddress(broker, mode) : broker;

    String hostForClient = serverAddress;
    bool connectedViaIp = false;
    final isAlreadyIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(broker);

    if (!useWs && (mode == 'tls' || mode == 'tcp'))  {
      if (isAlreadyIp) {
        if (_isBadIp(broker)) {
          throw Exception('آدرس IP وارد شده معتبر نیست');
        }
        hostForClient = broker;
        connectedViaIp = true;
      } else {
        final resolvedIp = await _resolveWithDoH(broker);

        if (resolvedIp != null) {
          hostForClient = resolvedIp;
          connectedViaIp = true;
        } else {
          throw Exception(
            'نتوانست آدرس سرور را پیدا کند.\n'
            'لطفاً اتصال اینترنت را بررسی کنید یا موقتاً از IP مستقیم استفاده کنید.',
          );
        }
      }
    }

    if (_generation != generation) {
      throw Exception('درخواست اتصال لغو شد');
    }
    final client = MqttServerClient.withPort(hostForClient, clientId, port);
    _client = client;
    client.logging(on: false);
    client.keepAlivePeriod = 30;
    client.autoReconnect = true;
    // mqtt_client performs the resubscription itself after reconnect.
    // Do not subscribe a second time from onAutoReconnected.
    client.resubscribeOnAutoReconnect = true;
    client.secure = mode == 'tls';
    client.connectTimeoutPeriod = 20000;

    if (connectedViaIp && mode == 'tls') {
      final expectedDomain =
          isAlreadyIp ? 'khanjanhome.duckdns.org' : broker;

      _client!.onBadCertificate = (Object cert) {
        // فقط گواهی دارای نام دامنه اختصاصی خانه پذیرفته می‌شود.
        if (expectedDomain.toLowerCase() != 'khanjanhome.duckdns.org') {
          return false;
        }
        if (cert is X509Certificate) {
          return _isCertificateForDomain(cert, 'khanjanhome.duckdns.org');
        }
        return false;
      };
    }

    if (useWs) {
      _client!.useWebSocket = true;
    }

    client.onConnected = () {
      if (_generation == generation && identical(_client, client)) {
        _connectionController.add(true);
      }
    };

    client.onDisconnected = () {
      if (_generation == generation && identical(_client, client)) {
        _connectionController.add(false);
        _espStatusController.add(false);
      }
    };

    client.onAutoReconnected = () {
      if (_generation == generation && identical(_client, client)) {
        _connectionController.add(true);
      }
    };

    final connMess = MqttConnectMessage()
        .withClientIdentifier(clientId)
        .startClean();

    if (settings.username.trim().isNotEmpty) {
      connMess.authenticateAs(
        settings.username.trim(),
        settings.password,
      );
    }
    _client!.connectionMessage = connMess;

    try {
      await client.connect();
    } catch (e) {
      _connectionController.add(false);
      _espStatusController.add(false);
      try {
        _client?.disconnect();
      } catch (_) {}
      _client = null;
      rethrow;
    }

    if (client.connectionStatus?.state == MqttConnectionState.connected &&
        _generation == generation && identical(_client, client)) {
      await _updatesSubscription?.cancel();
      _updatesSubscription = client.updates?.listen(
        _onMessage,
        onError: (Object error, StackTrace stack) {},
      );
      _connectionController.add(true);
      _subscribeAll();
    } else {
      _connectionController.add(false);
      _espStatusController.add(false);
      throw Exception('MQTT connection failed');
    }
  }

  String _heartbeatTopicFor(String statusTopic) {
    final topic = statusTopic.trim();
    final slash = topic.lastIndexOf('/');
    if (slash < 0) return 'heartbeat';
    return '${topic.substring(0, slash)}/heartbeat';
  }

  void _subscribeAll() {
    if (_client == null || _settings == null) return;
    final s = _settings!;

    if (s.temperatureTopic.trim().isNotEmpty) {
      _client!.subscribe(s.temperatureTopic.trim(), MqttQos.atLeastOnce);
    }
    if (s.espStatusTopic.trim().isNotEmpty) {
      _client!.subscribe(s.espStatusTopic.trim(), MqttQos.atLeastOnce);
      final heartbeatTopic = _heartbeatTopicFor(s.espStatusTopic);
      if (heartbeatTopic != s.espStatusTopic.trim()) {
        _client!.subscribe(heartbeatTopic, MqttQos.atLeastOnce);
      }
    }
    for (final r in s.relays) {
      if (r.stateTopic.trim().isNotEmpty) {
        _client!.subscribe(r.stateTopic.trim(), MqttQos.atLeastOnce);
      }
    }
  }

  void _onMessage(List<MqttReceivedMessage<MqttMessage>> events) {
    for (final event in events) {
      final topic = event.topic;
      final recMess = event.payload as MqttPublishMessage;
      final payload =
          MqttPublishPayload.bytesToStringAsString(recMess.payload.message)
              .trim();

      if (_settings == null) continue;

      final heartbeatTopic = _heartbeatTopicFor(_settings!.espStatusTopic);
      if (topic == heartbeatTopic) {
        if (recMess.header?.retain == true) continue;
        _espStatusController.add(true);
        continue;
      }

      if (topic == _settings!.espStatusTopic) {
        final normalized = payload.toLowerCase();
        if (normalized.contains('offline')) {
          _espStatusController.add(false);
        } else if (normalized.contains('online') ||
            normalized == 'on' ||
            normalized == '1' ||
            normalized == 'true') {
          if (recMess.header?.retain != true) {
            _espStatusController.add(true);
          }
        } else {
          if (recMess.header?.retain != true) {
            _espStatusController.add(false);
          }
        }
        continue;
      }

      if (topic == _settings!.temperatureTopic) {
        // A retained reading is still useful for the temperature card.
        // Only a live reading is evidence that the ESP32 is currently online.
        final temperature = _extractTemperature(payload);
        if (temperature != null) {
          _temperatureController.add(temperature);
          if (recMess.header?.retain != true) {
            _espStatusController.add(true);
          }
        }
        continue;
      }

      for (final r in _settings!.relays) {
        if (topic == r.stateTopic) {
          final on = payload.toUpperCase() == r.onPayload.toUpperCase() ||
              payload == '1' ||
              payload.toLowerCase() == 'true';
          _relayStateController.add({r.id: on});
          break;
        }
      }
    }
  }

  String? _extractTemperature(String payload) {
    final text = payload.trim();
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is num && decoded.isFinite) return decoded.toString();
      if (decoded is Map) {
        for (final key in ['temperature', 'temp', 'value', 't']) {
          final value = decoded[key];
          if (value is num && value.isFinite) return value.toString();
          if (value is String && double.tryParse(value.replaceAll(',', '.')) != null) {
            return value.trim().replaceAll(',', '.');
          }
        }
      }
    } catch (_) {}
    final normalized = text.replaceAll(',', '.');
    if (double.tryParse(normalized) != null) return normalized;
    final match = RegExp(r'-?\d+(?:\.\d+)?').firstMatch(normalized);
    return match?.group(0);
  }

  Future<bool> publish(String topic, String message) async {
    final client = _client;
    if (client == null || !isConnected) return false;
    try {
      final builder = MqttClientPayloadBuilder();
      builder.addString(message);
      client.publishMessage(topic, MqttQos.atLeastOnce, builder.payload!);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> toggleRelay(RelayConfig relay, bool turnOn) async {
    final payload = turnOn ? relay.onPayload : relay.offPayload;
    return publish(relay.commandTopic, payload);
  }

  Future<void> disconnect() async {
    // Invalidate callbacks before closing the old socket so a late callback
    // cannot paint a disconnected/replaced client as connected.
    _generation++;
    final oldClient = _client;
    _client = null;
    try {
      await _updatesSubscription?.cancel();
    } catch (_) {}
    _updatesSubscription = null;
    try {
      oldClient?.disconnect();
    } catch (_) {}
    _connectionController.add(false);
    _espStatusController.add(false);
  }

  Future<void> dispose() async {
    await disconnect();
    final pending = _connectInProgress;
    if (pending != null) {
      try { await pending; } catch (_) {}
    }
    await _connectionController.close();
    await _temperatureController.close();
    await _relayStateController.close();
    await _espStatusController.close();
  }
}
