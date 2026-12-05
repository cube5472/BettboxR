// Ядро генератора BettboxR — порт веб-генератора "РКН ОФФЛАЙН" (index.html).
// Чистый Dart без внешних зависимостей: парсеры ссылок и WG/AWG-конфигов,
// дедупликация, сборка mihomo YAML с собственным детерминированным эмиттером.
import 'dart:convert';
import 'dart:math';

import 'package:yaml/yaml.dart';

import 'generator_data.dart';
import 'v2ray_json.dart';

// ---------------- JSON-данные ----------------

Map<String, dynamic> _m(String key) =>
    jsonDecode(kGeneratorJson[key]!) as Map<String, dynamic>;

List<dynamic> _l(String key) =>
    jsonDecode(kGeneratorJson[key]!) as List<dynamic>;

final Map<String, dynamic> kDefaultDnsValues = _m('defaultDnsValues');
final Map<String, dynamic> kStaticObj = _m('staticObj');
// Универсальный дедуплицированный набор провайдеров и категории правил.
final Map<String, dynamic> kRuleProviders = _m('ruleProviders');
final Map<String, dynamic> kRuleCategories = _m('ruleCategories');
// Жёсткий порядок применения категорий: «base» всегда включена.
const List<String> kCategoryOrder = [
  'base',
  'ads',
  'torrents',
  'services',
  'games',
  'ru',
];
// Категории, управляемые чекбоксами (всё, кроме фиксированной базы).
const List<String> kSelectableCategories = [
  'ads',
  'torrents',
  'services',
  'games',
  'ru',
];
final List<dynamic> kProxyGroups = _l('proxyGroups');
// Пресеты сервисов/CDN и обход блокировок RU: {providers, rules}.
final Map<String, dynamic> kServiceRules = _m('serviceRules');
final Map<String, dynamic> kCdnRules = _m('cdnRules');
final Map<String, dynamic> kRuUnblock = _m('ruUnblock');

// Лейблы категорий правил для UI генератора (ключи kSelectableCategories).
final Map<String, String> kCategoryLabels = {
  'ads': 'Реклама и шпионаж → блок',
  'torrents': 'Торренты → DIRECT',
  'services': 'Сервисы: YouTube, Telegram, GitHub, Google Play',
  'games': 'Игры и лаунчеры → группа «Игры»',
  'ru': 'Россия и Microsoft/Apple → DIRECT',
};

final Map<String, String> kPresetLabels = {
  'telegram': 'Telegram',
  'discord': 'Discord',
  'youtube': 'YouTube',
  'ai': 'AI-сервисы',
  'twitter': 'Twitter / X',
  'instagram': 'Instagram',
  'facebook': 'Facebook',
  'whatsapp': 'WhatsApp',
  'ghostline': 'Ghostline (push без блокировок)',
};

final Map<String, String> kCdnLabels = {
  'cloudflare': 'Cloudflare',
  'akamai': 'Akamai',
  'aws': 'Amazon AWS',
  'fastly': 'Fastly',
};

// ---------------- Утилиты ----------------

final Random _random = Random();

String generateRandomPassword([int length = 16]) {
  const charset =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  final result = StringBuffer();
  for (var i = 0; i < length; i++) {
    result.write(charset[_random.nextInt(charset.length)]);
  }
  return result.toString();
}

String _randomSuffix([int length = 4]) {
  const charset = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final result = StringBuffer();
  for (var i = 0; i < length; i++) {
    result.write(charset[_random.nextInt(charset.length)]);
  }
  return result.toString();
}

String cleanSni(String? sni) {
  if (sni == null || sni.isEmpty) return '';
  final parts = sni.split(':');
  if (parts.length > 1 && RegExp(r'^\d+$').hasMatch(parts.last)) {
    return parts.sublist(0, parts.length - 1).join(':');
  }
  return sni;
}

/// URLSearchParams-совместимый разбор query ('+' = пробел, %XX декодируется,
/// берётся первое значение ключа).
class QueryMap {
  final Map<String, String> _map = {};
  final Set<String> _keys = {};

  QueryMap(String query) {
    for (final part in query.split('&')) {
      if (part.isEmpty) continue;
      final eq = part.indexOf('=');
      String rawKey, rawValue;
      if (eq == -1) {
        rawKey = part;
        rawValue = '';
      } else {
        rawKey = part.substring(0, eq);
        rawValue = part.substring(eq + 1);
      }
      final key = _decode(rawKey);
      _keys.add(key);
      if (!_map.containsKey(key)) {
        _map[key] = _decode(rawValue);
      }
    }
  }

  static String _decode(String s) {
    final withSpaces = s.replaceAll('+', ' ');
    try {
      return Uri.decodeComponent(withSpaces);
    } on Object {
      return withSpaces;
    }
  }

  String? get(String key) => _map[key];
  bool has(String key) => _keys.contains(key);
}

String? _decodeFragment(String fragment) {
  if (fragment.isEmpty) return null;
  try {
    return Uri.decodeComponent(fragment);
  } on Object {
    return fragment;
  }
}

Never _throwMissing() => throw Exception('Не хватает данных');

/// Пробует декодировать base64 (стандартный и URL-safe, с паддингом или без).
/// Возвращает null, если строка не является base64.
String? tryDecodeBase64(String input) {
  var s = input.trim().replaceAll(RegExp(r'\s+'), '');
  if (s.isEmpty || s.contains(':')) return null;
  s = s.replaceAll('-', '+').replaceAll('_', '/');
  final pad = (4 - (s.length % 4)) % 4;
  s += '=' * pad;
  try {
    return utf8.decode(base64Decode(s), allowMalformed: true);
  } on Object {
    return null;
  }
}

/// Разбирает "host:port", включая IPv6 вида [::1]:443.
Map<String, dynamic> _parseHostPort(String value) {
  final v = value.trim();
  if (v.startsWith('[')) {
    final m = RegExp(r'^\[(.+)\]:(\d+)$').firstMatch(v);
    if (m != null) {
      return <String, dynamic>{
        'host': m.group(1)!,
        'port': int.parse(m.group(2)!),
      };
    }
    return <String, dynamic>{'host': v, 'port': 0};
  }
  final idx = v.lastIndexOf(':');
  if (idx != -1) {
    final p = int.tryParse(v.substring(idx + 1));
    if (p != null) {
      return <String, dynamic>{'host': v.substring(0, idx), 'port': p};
    }
  }
  return <String, dynamic>{'host': v, 'port': 0};
}

// ---------------- Парсеры ссылок ----------------

Map<String, dynamic> parseVless(String url) {
  final parsed = Uri.parse(url);
  final uuid = parsed.userInfo;
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'VLESS';
  if (uuid.isEmpty || host.isEmpty || port <= 0) _throwMissing();
  final params = QueryMap(parsed.query);
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'vless',
    'server': host,
    'port': port,
    'uuid': uuid,
    'encryption': 'none',
    'flow': params.get('flow') ?? '',
    'client-fingerprint': params.get('fp') ?? 'chrome',
    'network': params.get('type') ?? 'tcp',
    'udp': true,
    'xudp': true,
    'skip-cert-verify': true,
  };
  if (params.get('insecure') == '0' || params.get('allowInsecure') == '0') {
    proxy['skip-cert-verify'] = false;
  }
  final cleanSniValue = cleanSni(params.get('sni') ?? '');
  if (params.get('security') == 'reality') {
    proxy['reality-opts'] = {
      'public-key': params.get('pbk') ?? '',
      'short-id': params.get('sid') ?? '',
    };
    proxy['tls'] = true;
    if (cleanSniValue.isNotEmpty) proxy['servername'] = cleanSniValue;
  } else {
    if (cleanSniValue.isNotEmpty) proxy['servername'] = cleanSniValue;
    if (params.get('security') == 'tls') proxy['tls'] = true;
    if (cleanSniValue.isNotEmpty && !params.has('security')) {
      proxy['tls'] = true;
    }
  }
  if (params.get('type') == 'ws') {
    proxy['network'] = 'ws';
    final wsOpts = <String, dynamic>{};
    final path = params.get('path');
    final wsHost = params.get('host');
    if (path != null) wsOpts['path'] = path;
    if (wsHost != null) wsOpts['headers'] = {'Host': wsHost};
    if (wsOpts.isNotEmpty) proxy['ws-opts'] = wsOpts;
    if (!params.has('alpn')) proxy['alpn'] = ['h2', 'http/1.1'];
  }
  if (params.get('type') == 'grpc') {
    // v2rayN кладет serviceName в path=; некоторые панели — в serviceName=.
    // Без него сервер отвечает обрывом (EOF) — узлы FishVPN grpc+reality.
    final serviceName = params.get('serviceName') ?? params.get('path');
    if (serviceName != null && serviceName.isNotEmpty) {
      proxy['grpc-opts'] = {'grpc-service-name': serviceName};
    }
  }
  // XHTTP / splithttp: ядро знает только network 'xhttp' и ждёт опции в
  // xhttp-opts. Без них path теряется, ядро стучится на '/' и сервер
  // отбивает запросы (transport/xhttp/config.go). Расширенные параметры
  // панели (v2rayN/xray) несут в параметре extra= — URL-закодированный
  // JSON (xmux/padding/session/uplink). Без них серверы с нестандартным
  // размещением session/uplink (cookie вместо path/body) молча не
  // работают: клиент кладёт данные не туда, сервер их не находит.
  // Значения extra перекрывают параметры URL — так же, как в v2ray-JSON.
  final linkType = params.get('type');
  if (linkType == 'xhttp' || linkType == 'splithttp') {
    proxy['network'] = 'xhttp';
    final eff = <dynamic, dynamic>{};
    final xPath = params.get('path');
    final xHost = params.get('host');
    final xMode = params.get('mode');
    if (xPath != null && xPath.isNotEmpty) eff['path'] = xPath;
    if (xHost != null && xHost.isNotEmpty) eff['host'] = xHost;
    if (xMode != null && xMode.isNotEmpty) eff['mode'] = xMode;
    final extraRaw = params.get('extra');
    if (extraRaw != null && extraRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(extraRaw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v == null || v == '') return;
            eff[k] = v;
          });
        }
      } on Object {
        // Битый extra не валим весь парсинг — разбираем по параметрам URL.
      }
    }
    final xhttpOpts = <String, dynamic>{};
    applyXhttpEffMapToOpts(eff, xhttpOpts);
    if (xhttpOpts.isNotEmpty) proxy['xhttp-opts'] = xhttpOpts;
  }
  final alpn = params.get('alpn');
  if (alpn != null) {
    final alpnArr = alpn
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (alpnArr.isNotEmpty) proxy['alpn'] = alpnArr;
  }
  return proxy;
}

Map<String, dynamic> parseTrojan(String url) {
  final parsed = Uri.parse(url);
  var password = parsed.userInfo;
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'Trojan';
  if (host.isEmpty || port <= 0) _throwMissing();
  if (password.isEmpty) password = generateRandomPassword();
  final params = QueryMap(parsed.query);
  final sni = cleanSni(params.get('sni') ?? '');
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'trojan',
    'server': host,
    'port': port,
    'password': password,
    'sni': sni,
    'client-fingerprint': params.get('fp') ?? 'chrome',
    'network': params.get('type') ?? 'tcp',
    'skip-cert-verify': true,
  };
  if (params.get('insecure') == '0' || params.get('allowInsecure') == '0') {
    proxy['skip-cert-verify'] = false;
  }
  if (params.get('security') == 'reality') {
    proxy['reality-opts'] = {
      'public-key': params.get('pbk') ?? '',
      'short-id': params.get('sid') ?? '',
    };
    proxy['tls'] = true;
    if (sni.isNotEmpty) proxy['servername'] = sni;
  } else {
    if (sni.isNotEmpty) {
      proxy['servername'] = sni;
      proxy['tls'] = true;
    }
    if (params.get('security') == 'tls') proxy['tls'] = true;
  }
  if (params.get('type') == 'ws') {
    proxy['network'] = 'ws';
    final wsOpts = <String, dynamic>{};
    final path = params.get('path');
    final wsHost = params.get('host');
    if (path != null) wsOpts['path'] = path;
    if (wsHost != null) wsOpts['headers'] = {'Host': wsHost};
    if (wsOpts.isNotEmpty) proxy['ws-opts'] = wsOpts;
    if (!params.has('alpn')) proxy['alpn'] = ['h2', 'http/1.1'];
  }
  if (params.get('type') == 'grpc') {
    // v2rayN кладет serviceName в path=; некоторые панели — в serviceName=.
    final serviceName = params.get('serviceName') ?? params.get('path');
    if (serviceName != null && serviceName.isNotEmpty) {
      proxy['grpc-opts'] = {'grpc-service-name': serviceName};
    }
  }
  final alpn = params.get('alpn');
  if (alpn != null) {
    final alpnArr = alpn
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (alpnArr.isNotEmpty) proxy['alpn'] = alpnArr;
  }
  return proxy;
}

Map<String, dynamic> parseHysteria2(String url) {
  final parsed = Uri.parse(url);
  var password = parsed.userInfo;
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'Hysteria2';
  if (host.isEmpty || port <= 0) _throwMissing();
  if (password.isEmpty) password = generateRandomPassword();
  final params = QueryMap(parsed.query);
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'hysteria2',
    'server': host,
    'port': port,
    'password': password,
    // realm — вариант ссылок hy2+realm: подмена SNI (зеркало конвертера ядра).
    'sni': cleanSni(params.get('sni') ?? params.get('realm') ?? ''),
    'skip-cert-verify': true,
    'up': '',
    'down': '',
    'fingerprint': '',
  };
  if (params.get('insecure') == '0' || params.get('allowInsecure') == '0') {
    proxy['skip-cert-verify'] = false;
  }
  final alpn = params.get('alpn');
  if (alpn != null) {
    final alpnArr = alpn
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (alpnArr.isNotEmpty) proxy['alpn'] = alpnArr;
  }
  final up = params.get('up');
  if (up != null) {
    final upVal = int.tryParse(up);
    proxy['up'] = upVal ?? up;
  }
  final down = params.get('down');
  if (down != null) {
    final downVal = int.tryParse(down);
    proxy['down'] = downVal ?? down;
  }
  final obfs = params.get('obfs');
  if (obfs != null) {
    proxy['obfs'] = obfs;
    final obfsPassword = params.get('obfs-password');
    if (obfsPassword != null) proxy['obfs-password'] = obfsPassword;
  }
  final fmRaw = params.get('fm');
  if (fmRaw != null && !proxy.containsKey('obfs-password')) {
    try {
      final fm = jsonDecode(Uri.decodeComponent(fmRaw)) as Map<String, dynamic>;
      final udp = fm['udp'];
      if (udp is List) {
        for (final u in udp) {
          if (u is Map<String, dynamic> &&
              u['type'] == 'salamander' &&
              u['settings'] is Map &&
              (u['settings'] as Map)['password'] != null) {
            proxy['obfs'] ??= 'salamander';
            proxy['obfs-password'] = (u['settings'] as Map)['password'];
            break;
          }
        }
      }
    } on Object {
      // fm — необязательное поле: некорректный JSON просто игнорируем.
    }
  }
  return proxy;
}

Map<String, dynamic> parseSS(String url) {
  // Форматы:
  //  1) SIP002:      ss://base64(method:pass)@host:port#name  (или открытым текстом)
  //  2) Legacy:      ss://base64(method:pass@host:port)#name
  //  3) SIP003:      ?plugin=obfs-local;obfs=http;obfs-host=...
  final hashIdx = url.indexOf('#');
  final bodyAndQuery = hashIdx == -1
      ? url.substring(5)
      : url.substring(5, hashIdx);
  final name = hashIdx == -1
      ? 'SS'
      : (_decodeFragment(url.substring(hashIdx + 1)) ?? 'SS');
  final qIdx = bodyAndQuery.indexOf('?');
  final body = qIdx == -1 ? bodyAndQuery : bodyAndQuery.substring(0, qIdx);
  final query = qIdx == -1 ? '' : bodyAndQuery.substring(qIdx + 1);

  var method = '';
  var password = '';
  var host = '';
  var port = 0;

  final at = body.lastIndexOf('@');
  if (at != -1) {
    // SIP002: userinfo@host:port
    final userInfo = body.substring(0, at);
    final hostPort = _parseHostPort(body.substring(at + 1));
    host = hostPort['host'] as String;
    port = hostPort['port'] as int;
    if (userInfo.contains(':')) {
      // открытым текстом method:password (возможно percent-encoded)
      final colon = userInfo.indexOf(':');
      method =
          _decodeFragment(userInfo.substring(0, colon)) ??
          userInfo.substring(0, colon);
      password =
          _decodeFragment(userInfo.substring(colon + 1)) ??
          userInfo.substring(colon + 1);
    } else {
      final decoded = tryDecodeBase64(Uri.decodeComponent(userInfo));
      if (decoded != null) {
        final colon = decoded.indexOf(':');
        if (colon != -1) {
          method = decoded.substring(0, colon);
          password = decoded.substring(colon + 1);
        }
      }
    }
  } else {
    // Legacy: всё тело — base64 от method:password@host:port
    final decoded = tryDecodeBase64(Uri.decodeComponent(body));
    if (decoded != null) {
      final at2 = decoded.lastIndexOf('@');
      final colon = decoded.indexOf(':');
      if (at2 != -1 && colon != -1 && colon < at2) {
        method = decoded.substring(0, colon);
        password = decoded.substring(colon + 1, at2);
        final hostPort = _parseHostPort(decoded.substring(at2 + 1));
        host = hostPort['host'] as String;
        port = hostPort['port'] as int;
      }
    }
  }

  if (method.isEmpty || password.isEmpty || host.isEmpty || port <= 0) {
    _throwMissing();
  }

  final proxy = <String, dynamic>{
    'name': name,
    'type': 'ss',
    'server': host,
    'port': port,
    'cipher': method,
    'password': password,
    'skip-cert-verify': true,
  };

  // SIP003 plugin
  final pluginRaw = QueryMap(query).get('plugin');
  if (pluginRaw != null && pluginRaw.isNotEmpty) {
    final parts = pluginRaw.split(';');
    final pluginName = parts.first.trim().toLowerCase();
    final opts = <String, String>{};
    for (final part in parts.skip(1)) {
      final eq = part.indexOf('=');
      if (eq == -1) continue;
      opts[part.substring(0, eq).trim()] = part.substring(eq + 1).trim();
    }
    if (pluginName.contains('obfs')) {
      proxy['plugin'] = 'obfs';
      proxy['plugin-opts'] = {
        'mode': opts['obfs'] ?? 'http',
        if (opts['obfs-host'] != null) 'host': opts['obfs-host'],
      };
    } else if (pluginName.contains('v2ray-plugin')) {
      proxy['plugin'] = 'v2ray-plugin';
      proxy['plugin-opts'] = {
        'mode': 'websocket',
        if (opts['host'] != null) 'host': opts['host'],
        if (opts['path'] != null) 'path': opts['path'],
        if (opts.containsKey('tls')) 'tls': true,
      };
    }
  }
  return proxy;
}

Map<String, dynamic> parseTUIC(String url) {
  final parsed = Uri.parse(url);
  final uuid = parsed.userInfo;
  var password = '';
  final colon = uuid.indexOf(':');
  String uuidPart;
  if (colon != -1) {
    uuidPart = uuid.substring(0, colon);
    password = uuid.substring(colon + 1);
  } else {
    uuidPart = uuid;
  }
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'TUIC';
  if (host.isEmpty || port <= 0) _throwMissing();
  final params = QueryMap(parsed.query);
  final skipCert =
      (params.get('insecure') == '0' || params.get('allowInsecure') == '0')
      ? false
      : true;
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'tuic',
    'server': host,
    'port': port,
    'sni': cleanSni(params.get('sni') ?? ''),
    'skip-cert-verify': skipCert,
  };
  // TUIC v5 (uuid:password в userinfo): поле token заполнять НЕЛЬЗЯ —
  // ядро при непустом token создаёт клиента TUIC v4 (NewPoolClientV4),
  // и v5-сервер отвечает молчаливым таймаутом. token — только для
  // ссылок v4, где в userinfo нет ':' (см. protocol.md / tuic.go:271).
  if (uuidPart.isNotEmpty && password.isNotEmpty) {
    proxy['uuid'] = uuidPart;
    proxy['password'] = password;
  } else if (uuidPart.isNotEmpty) {
    proxy['token'] = uuidPart;
  }
  final cc = params.get('congestion_control');
  if (cc != null) proxy['congestion-controller'] = cc;
  final urm = params.get('udp_relay_mode');
  if (urm != null) proxy['udp-relay-mode'] = urm;
  final alpn = params.get('alpn');
  if (alpn != null) {
    final alpnArr = alpn
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (alpnArr.isNotEmpty) proxy['alpn'] = alpnArr;
  }
  return proxy;
}

Map<String, dynamic> parseAnytls(String url) {
  final parsed = Uri.parse(url);
  var password = parsed.userInfo;
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'Anytls';
  if (host.isEmpty || port <= 0) _throwMissing();
  if (password.isEmpty) password = generateRandomPassword();
  final params = QueryMap(parsed.query);
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'anytls',
    'server': host,
    'port': port,
    'password': password,
    'sni': cleanSni(params.get('sni') ?? ''),
    'udp': true,
  };
  final insecure =
      params.get('insecure') == '1' || params.get('allowInsecure') == '1';
  if (insecure) proxy['skip-cert-verify'] = true;
  final alpn = params.get('alpn');
  if (alpn != null) {
    final alpnArr = alpn
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (alpnArr.isNotEmpty) proxy['alpn'] = alpnArr;
  }
  return proxy;
}

/// Сборка карты MASQUE-прокси (общая для masque:// и warp:// ссылок).
Map<String, dynamic> _masqueMap({
  required String host,
  required int port,
  required String name,
  required QueryMap params,
  String? privateKey,
}) {
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'masque',
    'server': host,
    'port': port,
    'private-key': privateKey ?? params.get('private-key') ?? '',
    'public-key': params.get('public-key') ?? '',
    'ip': params.get('ip') ?? '',
    'ipv6': params.get('ipv6') ?? '',
    'mtu': int.tryParse(params.get('mtu') ?? '') ?? 1280,
    'udp': true,
    'sni': params.get('sni') ?? '',
    'network': params.get('network') ?? 'masque',
  };
  final insecure =
      params.get('insecure') == '1' || params.get('allowInsecure') == '1';
  if (insecure) proxy['skip-cert-verify'] = true;
  if (params.has('remote-dns-resolve')) {
    proxy['remote-dns-resolve'] = params.get('remote-dns-resolve') == 'true';
  }
  final dns = params.get('dns');
  if (dns != null) {
    proxy['dns'] = dns
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  } else {
    proxy['dns'] = ['1.1.1.1', '1.0.0.1'];
  }
  for (final key in ['private-key', 'public-key', 'ip', 'ipv6', 'sni']) {
    final v = proxy[key];
    if (v == null || (v is String && v.isEmpty)) {
      proxy.remove(key);
    }
  }
  return proxy;
}

Map<String, dynamic> parseMasque(String url) {
  final parsed = Uri.parse(url);
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'MASQUE';
  if (host.isEmpty || port <= 0) _throwMissing();
  final params = QueryMap(parsed.query);
  return _masqueMap(
    host: host,
    port: port,
    name: name,
    params: params,
    privateKey: parsed.userInfo.isNotEmpty ? parsed.userInfo : null,
  );
}

/// Первое непустое значение среди алиасов ключа query.
String? _q(QueryMap params, List<String> names) {
  for (final n in names) {
    final v = params.get(n);
    if (v != null && v.isNotEmpty) return v;
  }
  return null;
}

/// reserved из ссылки: "1,2,3" / "[1,2,3]" / base64-строка из 3 байт.
List<int>? _parseReserved(String? raw) {
  if (raw == null) return null;
  var t = raw.trim();
  if (t.isEmpty) return null;
  if (t.startsWith('[') && t.endsWith(']')) {
    t = t.substring(1, t.length - 1);
  }
  if (t.contains(',')) {
    final list = <int>[];
    for (final part in t.split(',')) {
      final v = int.tryParse(part.trim());
      if (v == null || v < 0 || v > 255) return null;
      list.add(v);
    }
    return list.length == 3 ? list : null;
  }
  var s = t.replaceAll('-', '+').replaceAll('_', '/');
  final pad = (4 - (s.length % 4)) % 4;
  s += '=' * pad;
  try {
    final bytes = base64Decode(s);
    if (bytes.length == 3) return bytes;
  } on Object {
    // Не base64 — reserved просто отсутствует.
  }
  return null;
}

/// Известный публичный ключ WireGuard-пира Cloudflare WARP.
const String kWarpPeerPublicKey =
    'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=';

/// warp:// — Cloudflare WARP. Приватный ключ — в userinfo либо query
/// (private-key/privatekey/key). Два варианта:
///  • по умолчанию — WARP over MASQUE (type: masque, порт по умолчанию 443);
///  • network=wireguard|wg или наличие reserved — WireGuard
///    (type: wireguard, порт по умолчанию 2408, reserved из ссылки).
Map<String, dynamic> parseWarp(String url) {
  final parsed = Uri.parse(url);
  final params = QueryMap(parsed.query);
  final privateKey = parsed.userInfo.isNotEmpty
      ? parsed.userInfo
      : (_q(params, const [
              'private-key',
              'privatekey',
              'private_key',
              'key',
            ]) ??
            '');
  final name = _decodeFragment(parsed.fragment) ?? 'WARP';
  var host = parsed.host;
  var port = parsed.port;
  final endpoint = _q(params, const ['endpoint', 'server']);
  if (endpoint != null) {
    final hp = _parseHostPort(endpoint);
    final h = hp['host'] as String?;
    if (h != null && h.isNotEmpty) host = h;
    final p = hp['port'] as int?;
    if (p != null && p > 0) port = p;
  }
  final reserved = _parseReserved(
    _q(params, const ['reserved', 'reserved-bytes']),
  );
  final networkHint = (_q(params, const ['network', 'mode']) ?? '')
      .toLowerCase();
  final useWireguard =
      networkHint == 'wireguard' || networkHint == 'wg' || reserved != null;
  if (useWireguard) {
    if (privateKey.isEmpty) _throwMissing();
    final address =
        _q(params, const ['address', 'addr', 'ip']) ?? '172.16.0.2/32';
    var ip = '';
    for (final a in address.split(',')) {
      final v = a.trim().split('/')[0].trim();
      if (v.isNotEmpty && !v.contains(':')) {
        ip = v;
        break;
      }
    }
    final data = <String, dynamic>{
      'privateKey': privateKey,
      'publicKey':
          _q(params, const [
            'public-key',
            'publickey',
            'public_key',
            'peer',
            'peer-key',
          ]) ??
          kWarpPeerPublicKey,
      'ip': ip.isEmpty ? '172.16.0.2' : ip,
      'dns': _q(params, const ['dns']) ?? '1.1.1.1,1.0.0.1',
      'keepalive':
          int.tryParse(
            _q(params, const ['keepalive', 'persistent-keepalive']) ?? '',
          ) ??
          25,
      'mtu': int.tryParse(_q(params, const ['mtu']) ?? '') ?? 1280,
      'server': host.isEmpty ? 'engage.cloudflareclient.com' : host,
      'port': port > 0 ? port : 2408,
    };
    final proxy = createWgProxy(data);
    proxy['name'] = name;
    if (reserved != null) proxy['reserved'] = reserved;
    return proxy;
  }
  if (host.isEmpty) host = 'engage.cloudflareclient.com';
  if (port <= 0) port = 443;
  if (privateKey.isEmpty) _throwMissing();
  return _masqueMap(
    host: host,
    port: port,
    name: name,
    params: params,
    privateKey: privateKey,
  );
}

/// awg:// / wg:// / amnezia:// — ссылка на WireGuard/AmneziaWG-нод:
/// scheme://[private-key@]host:port?params#name (приватный ключ может быть
/// и в query: private-key/privkey). Amnezia-параметры (jc/jmin/jmax/s1-s4/
/// h1-h4/i1-i5, v3-поля) уходят в amnezia-wg-option.
Map<String, dynamic> parseAwg(String url) {
  final parsed = Uri.parse(url);
  final params = QueryMap(parsed.query);
  final privateKey = parsed.userInfo.isNotEmpty
      ? parsed.userInfo
      : (_q(params, const [
              'private-key',
              'privatekey',
              'privkey',
              'private_key',
            ]) ??
            '');
  if (privateKey.isEmpty) _throwMissing();
  var host = parsed.host;
  var port = parsed.port;
  final endpoint = _q(params, const ['endpoint', 'server']);
  if (endpoint != null) {
    final hp = _parseHostPort(endpoint);
    final h = hp['host'] as String?;
    if (h != null && h.isNotEmpty) host = h;
    final p = hp['port'] as int?;
    if (p != null && p > 0) port = p;
  }
  if (host.isEmpty || port <= 0) _throwMissing();
  final publicKey = _q(params, const [
    'public-key',
    'publickey',
    'public_key',
    'peer',
    'peer-key',
    'peerkey',
    'server-key',
    'serverkey',
    'pk',
  ]);
  if (publicKey == null || publicKey.isEmpty) _throwMissing();
  final data = <String, dynamic>{
    'privateKey': privateKey,
    'publicKey': publicKey,
  };
  data['server'] = host;
  data['port'] = port;
  final psk = _q(params, const [
    'pre-shared-key',
    'presharedkey',
    'preshared-key',
    'psk',
  ]);
  if (psk != null) data['psk'] = psk;
  final address = _q(params, const [
    'address',
    'addresses',
    'addr',
    'ip',
    'local-address',
  ]);
  if (address != null) {
    for (final a in address.split(',')) {
      final ip = a.trim().split('/')[0].trim();
      if (ip.isNotEmpty && !ip.contains(':')) {
        data['ip'] = ip;
        break;
      }
    }
  }
  final dns = _q(params, const ['dns']);
  if (dns != null) data['dns'] = dns;
  final mtu = int.tryParse(_q(params, const ['mtu']) ?? '');
  if (mtu != null) data['mtu'] = mtu;
  final keepalive = int.tryParse(
    _q(params, const [
          'keepalive',
          'persistent-keepalive',
          'persistentkeepalive',
        ]) ??
        '',
  );
  if (keepalive != null) data['keepalive'] = keepalive;
  final allowed = _q(params, const ['allowed-ips', 'allowedips']);
  if (allowed != null) data['allowedIPs'] = allowed;
  // Целочисленные параметры обфускации AmneziaWG.
  for (final key in const ['jc', 'jmin', 'jmax', 's1', 's2', 's3', 's4']) {
    final v = int.tryParse(_q(params, [key, key.toUpperCase()]) ?? '');
    if (v != null) data[key] = v;
  }
  // H1-H4 — строки (ядро v2+ принимает и диапазоны), I1-I5 — строки.
  for (final key in const [
    'h1',
    'h2',
    'h3',
    'h4',
    'i1',
    'i2',
    'i3',
    'i4',
    'i5',
  ]) {
    final v = _q(params, [key, key.toUpperCase()]);
    if (v != null) data[key] = v;
  }
  // Поля AmneziaWG v3 — те же имена, что в секции [Interface] конфига.
  const v3Map = {
    'header-protection-key': 'headerProtectionKey',
    'headerprotectionkey': 'headerProtectionKey',
    'content-padding-addition': 'contentPaddingAddition',
    'contentpaddingaddition': 'contentPaddingAddition',
    'rekey-after-time': 'rekeyAfterTime',
    'rekeyaftertime': 'rekeyAfterTime',
    'rekey-timeout': 'rekeyTimeout',
    'rekeytimeout': 'rekeyTimeout',
    'reject-after-time': 'rejectAfterTime',
    'rejectaftertime': 'rejectAfterTime',
    'keepalive-timeout': 'keepaliveTimeout',
    'keepalivetimeout': 'keepaliveTimeout',
    'max-handshake-attempts': 'maxHandshakeAttempts',
    'maxhandshakeattempts': 'maxHandshakeAttempts',
    'random-trailers': 'randomTrailers',
    'randomtrailers': 'randomTrailers',
    'disable-cookies': 'disableCookies',
    'disablecookies': 'disableCookies',
  };
  v3Map.forEach((param, field) {
    final v = params.get(param);
    if (v != null && v.isNotEmpty) data[field] = v;
  });
  final proxy = createWgProxy(data);
  final name = _decodeFragment(parsed.fragment);
  if (name != null && name.isNotEmpty) proxy['name'] = name;
  final reserved = _parseReserved(
    _q(params, const ['reserved', 'reserved-bytes']),
  );
  if (reserved != null) proxy['reserved'] = reserved;
  return proxy;
}

/// ssr:// — ShadowsocksR. После base64-декода тела:
/// host:port:protocol:method:obfs:base64pass/?obfsparam=…&protoparam=…&remarks=…
/// (параметры — urlsafe-base64). Зеркало конвертера ядра (converter.go).
Map<String, dynamic> parseSsr(String url) {
  final body = url.substring('ssr://'.length).trim();
  final decoded = tryDecodeBase64(body);
  if (decoded == null) {
    throw Exception('ssr: не удалось декодировать base64');
  }
  final slash = decoded.indexOf('/?');
  if (slash == -1) {
    throw Exception('ssr: отсутствует блок параметров /?');
  }
  var parts = decoded.substring(0, slash).split(':');
  if (parts.length < 6) {
    throw Exception('ssr: неверный формат до /?');
  }
  if (parts.length > 6) {
    // IPv6-хост содержит ':' — хостом считаем всё до последних пяти полей.
    parts = [
      parts.sublist(0, parts.length - 5).join(':'),
      ...parts.sublist(parts.length - 5),
    ];
  }
  final host = parts[0];
  final port = int.tryParse(parts[1]);
  if (host.isEmpty || port == null || port <= 0) _throwMissing();
  String? paramB64(String? v) {
    if (v == null || v.isEmpty) return null;
    return tryDecodeBase64(v) ?? v;
  }

  final params = QueryMap(decoded.substring(slash + 2));
  final proxy = <String, dynamic>{
    'name': paramB64(params.get('remarks')) ?? 'SSR',
    'type': 'ssr',
    'server': host,
    'port': port,
    'cipher': parts[3],
    'password': tryDecodeBase64(parts[5]) ?? parts[5],
    'obfs': parts[4],
    'protocol': parts[2],
    'udp': true,
  };
  final obfsParam = paramB64(params.get('obfsparam'));
  if (obfsParam != null) proxy['obfs-param'] = obfsParam;
  final protoParam = paramB64(params.get('protoparam'));
  if (protoParam != null) proxy['protocol-param'] = protoParam;
  return proxy;
}

/// socks:// socks5:// socks5h:// http:// https:// — ссылки на SOCKS5/HTTP
/// прокси (зеркало конвертера ядра). Userinfo — «user:pass» либо base64
/// от него. Для https добавляется tls.
Map<String, dynamic> parseSocksHttp(String url) {
  final parsed = Uri.parse(url);
  final scheme = parsed.scheme.toLowerCase();
  final host = parsed.host;
  final port = parsed.port;
  if (host.isEmpty || port <= 0) _throwMissing();
  final name = _decodeFragment(parsed.fragment) ?? '$host:$port';
  var username = '';
  var password = '';
  if (parsed.userInfo.isNotEmpty) {
    final raw = parsed.userInfo;
    if (raw.contains(':')) {
      final idx = raw.indexOf(':');
      username = Uri.decodeComponent(raw.substring(0, idx));
      password = Uri.decodeComponent(raw.substring(idx + 1));
    } else {
      final dec = tryDecodeBase64(raw);
      if (dec != null && dec.contains(':')) {
        final idx = dec.indexOf(':');
        username = dec.substring(0, idx);
        password = dec.substring(idx + 1);
      } else {
        username = Uri.decodeComponent(raw);
      }
    }
  }
  final params = QueryMap(parsed.query);
  final isSocks =
      scheme == 'socks' || scheme == 'socks5' || scheme == 'socks5h';
  final proxy = <String, dynamic>{
    'name': name,
    'type': isSocks ? 'socks5' : 'http',
    'server': host,
    'port': port,
    'username': username,
    'password': password,
    'skip-cert-verify': true,
  };
  if (scheme == 'https') proxy['tls'] = true;
  if (params.get('udp') == '1' || params.get('udp') == 'true') {
    proxy['udp'] = true;
  }
  if (params.get('insecure') == '0') proxy['skip-cert-verify'] = false;
  return proxy;
}

Map<String, dynamic> parseHysteria(String url) {
  final parsed = Uri.parse(url);
  final host = parsed.host;
  final port = parsed.port;
  final name = _decodeFragment(parsed.fragment) ?? 'Hysteria';
  if (host.isEmpty || port <= 0) _throwMissing();
  final params = QueryMap(parsed.query);
  // Скорости: в ссылках hysteria1 — upmbps/downmbps, ядро ждёт up/down
  // (целое = Mbps). При 0/пустом ядро отвечает «invalid upload speed: 0»
  // и валидация ВСЕГО конфига падает, поэтому 0 заменяем дефолтом 100.
  var up = int.tryParse(params.get('up') ?? '') ?? 0;
  if (up <= 0) up = int.tryParse(params.get('upmbps') ?? '') ?? 0;
  if (up <= 0) up = 100;
  var down = int.tryParse(params.get('down') ?? '') ?? 0;
  if (down <= 0) down = int.tryParse(params.get('downmbps') ?? '') ?? 0;
  if (down <= 0) down = 100;
  // В ссылке auth — открытая строка; у ядра auth-str — открытый текст,
  // а auth — base64. Кладём в auth-str, иначе сервер отклонит авторизацию.
  var authStr = params.get('auth-str') ?? '';
  if (authStr.isEmpty) authStr = params.get('auth') ?? '';
  final proxy = <String, dynamic>{
    'name': name,
    'type': 'hysteria',
    'server': host,
    'port': port,
    'auth-str': authStr,
    'up': up,
    'down': down,
    'skip-cert-verify': true,
  };
  if (params.get('insecure') == '0' || params.get('allowInsecure') == '0') {
    proxy['skip-cert-verify'] = false;
  }
  final obfs = params.get('obfs');
  if (obfs != null) {
    proxy['obfs'] = obfs;
    final obfsPassword = params.get('obfs-password') ?? params.get('obfsParam');
    if (obfsPassword != null) proxy['obfs-password'] = obfsPassword;
  }
  final sni = params.get('sni') ?? params.get('peer');
  if (sni != null) {
    proxy['sni'] = sni;
    proxy['servername'] = sni;
  }
  return proxy;
}

Map<String, dynamic> parseVmess(String url) {
  var b64 = url.replaceFirst('vmess://', '');
  // Поддержка URL-safe base64 и отсутствующего паддинга.
  b64 = b64.replaceAll('-', '+').replaceAll('_', '/');
  final pad = (4 - (b64.length % 4)) % 4;
  b64 += '=' * pad;
  Map<String, dynamic> json;
  try {
    json = jsonDecode(utf8.decode(base64Decode(b64))) as Map<String, dynamic>;
  } on Object {
    throw Exception('Невалидный VMess URL');
  }
  // Обязательны только адрес, порт и uuid — остальные поля опциональны.
  final add = '${json['add'] ?? ''}';
  final id = '${json['id'] ?? ''}';
  final port = int.tryParse('${json['port'] ?? ''}') ?? 0;
  if (add.isEmpty || id.isEmpty || port <= 0) _throwMissing();
  final net = '${json['net'] ?? ''}';
  final host = '${json['host'] ?? ''}';
  final path = '${json['path'] ?? ''}';
  final sni = '${json['sni'] ?? ''}';
  final tlsRaw = '${json['tls'] ?? ''}'.toLowerCase();
  final ps = '${json['ps'] ?? ''}';
  final scy = '${json['scy'] ?? ''}';
  final proxy = <String, dynamic>{
    'name': ps.isNotEmpty ? ps : 'VMess',
    'type': 'vmess',
    'server': add,
    'port': port,
    'uuid': id,
    'alterId': int.tryParse('${json['aid'] ?? 0}') ?? 0,
    'cipher': scy.isNotEmpty ? scy : 'auto',
    'network': net.isNotEmpty ? net : 'tcp',
    'client-fingerprint': 'chrome',
    'skip-cert-verify': true,
    'udp': true,
  };
  if (tlsRaw == 'tls' || tlsRaw == 'true') {
    proxy['tls'] = true;
    if (sni.isNotEmpty) {
      proxy['servername'] = sni;
    } else if (host.isNotEmpty) {
      proxy['servername'] = host;
    }
  }
  if (net == 'ws') {
    final wsOpts = <String, dynamic>{};
    if (path.isNotEmpty) wsOpts['path'] = path;
    if (host.isNotEmpty) wsOpts['headers'] = {'Host': host};
    if (wsOpts.isNotEmpty) proxy['ws-opts'] = wsOpts;
  } else if (net == 'h2' || net == 'http') {
    proxy['network'] = 'h2';
    final h2Opts = <String, dynamic>{};
    if (path.isNotEmpty) h2Opts['path'] = path;
    if (host.isNotEmpty) h2Opts['host'] = host;
    if (h2Opts.isNotEmpty) proxy['h2-opts'] = h2Opts;
  } else if (net == 'grpc') {
    final grpcOpts = <String, dynamic>{};
    final serviceName = '${json['serviceName'] ?? ''}';
    if (path.isNotEmpty) {
      grpcOpts['grpc-service-name'] = path;
    } else if (serviceName.isNotEmpty) {
      grpcOpts['grpc-service-name'] = serviceName;
    }
    if (grpcOpts.isNotEmpty) proxy['grpc-opts'] = grpcOpts;
  } else if (net == 'xhttp' || net == 'splithttp') {
    // xhttp у vmess-ссылок (net: "xhttp"): path/host лежат в JSON,
    // mode — если панель его заполнила.
    proxy['network'] = 'xhttp';
    final xhttpOpts = <String, dynamic>{};
    if (path.isNotEmpty) xhttpOpts['path'] = path;
    if (host.isNotEmpty) xhttpOpts['host'] = host;
    final vmMode = '${json['mode'] ?? ''}';
    if (vmMode.isNotEmpty) xhttpOpts['mode'] = vmMode;
    if (xhttpOpts.isNotEmpty) proxy['xhttp-opts'] = xhttpOpts;
  } else if (net == 'tcp' && '${json['type'] ?? ''}' == 'http') {
    proxy['network'] = 'http';
    final httpOpts = <String, dynamic>{};
    if (path.isNotEmpty) httpOpts['path'] = [path];
    if (host.isNotEmpty) {
      httpOpts['headers'] = {
        'Host': [host],
      };
    }
    if (httpOpts.isNotEmpty) proxy['http-opts'] = httpOpts;
  }
  return proxy;
}

Map<String, dynamic> parseProxyLink(String line) {
  final l = line.trim();
  if (l.startsWith('vless://')) return parseVless(l);
  if (l.startsWith('trojan://')) return parseTrojan(l);
  if (l.startsWith('ss://')) return parseSS(l);
  if (l.startsWith('hy2://') || l.startsWith('hysteria2://')) {
    return parseHysteria2(l);
  }
  if (l.startsWith('tuic://')) return parseTUIC(l);
  if (l.startsWith('anytls://')) return parseAnytls(l);
  if (l.startsWith('masque://')) return parseMasque(l);
  if (l.startsWith('hysteria://')) return parseHysteria(l);
  if (l.startsWith('vmess://')) return parseVmess(l);
  if (l.startsWith('warp://')) return parseWarp(l);
  if (l.startsWith('awg://') ||
      l.startsWith('amnezia://') ||
      l.startsWith('wg://')) {
    return parseAwg(l);
  }
  if (l.startsWith('ssr://')) return parseSsr(l);
  if (l.startsWith('socks5://') ||
      l.startsWith('socks://') ||
      l.startsWith('socks5h://') ||
      l.startsWith('https://') ||
      l.startsWith('http://')) {
    return parseSocksHttp(l);
  }
  if (l.startsWith('hy2+realm://') || l.startsWith('hysteria2+realm://')) {
    return parseHysteria2(l);
  }
  throw Exception('Неизвестный тип: ${l.substring(0, l.length.clamp(0, 20))}');
}

// ---------------- WG / AWG (INI) ----------------

Map<String, dynamic> createWgProxy(Map<String, dynamic> data) {
  var allowedIps = <String>[];
  final rawAllowed = data['allowedIPs'];
  if (rawAllowed is String) {
    allowedIps = rawAllowed
        .split(RegExp(r'[\s,]+'))
        .where((s) => s.isNotEmpty)
        .toList();
  }
  if (allowedIps.isEmpty) allowedIps = ['0.0.0.0/0'];
  allowedIps = allowedIps.where((ip) => !ip.contains(':')).toList();
  if (allowedIps.isEmpty) allowedIps = ['0.0.0.0/0'];

  final isAmnezia =
      data.containsKey('jc') ||
      data.containsKey('s1') ||
      data['headerProtectionKey'] != null ||
      data['contentPaddingAddition'] != null ||
      data['randomTrailers'] != null ||
      data['disableCookies'] != null ||
      data.containsKey('s3') ||
      data.containsKey('s4');

  final newProxy = <String, dynamic>{
    'name': (isAmnezia ? 'AWG-' : 'WG-') + _randomSuffix(),
    'type': 'wireguard',
    'server': data['server'] ?? '',
    'port': data['port'] ?? 0,
    'ip': data['ip'] ?? '',
    'private-key': data['privateKey'],
    'public-key': data['publicKey'],
    'udp': true,
    'dns': data['dns'] is String
        ? (data['dns'] as String)
              .split(RegExp(r'[\s,]+'))
              .where((s) => s.isNotEmpty)
              .toList()
        : (data['dns'] ?? ['1.1.1.1', '1.0.0.1']),
    'allowed-ips': allowedIps,
    'persistent-keepalive': data['keepalive'] ?? 25,
    'pre-shared-key': data['psk'],
    'mtu': data['mtu'] ?? 1420,
  };
  if (isAmnezia) {
    final awg = <String, dynamic>{};
    final isV3 =
        (data['headerProtectionKey'] as String?)?.isNotEmpty == true ||
        (data['contentPaddingAddition'] as String?)?.isNotEmpty == true ||
        (data['rekeyAfterTime'] as String?)?.isNotEmpty == true ||
        (data['rekeyTimeout'] as String?)?.isNotEmpty == true ||
        (data['rejectAfterTime'] as String?)?.isNotEmpty == true ||
        (data['keepaliveTimeout'] as String?)?.isNotEmpty == true ||
        (data['maxHandshakeAttempts'] as String?)?.isNotEmpty == true ||
        (data['randomTrailers'] as String?)?.isNotEmpty == true ||
        (data['disableCookies'] as String?)?.isNotEmpty == true;
    if (isV3) awg['version'] = 3;
    if (data.containsKey('jc')) awg['jc'] = data['jc'];
    if (data.containsKey('jmin')) awg['jmin'] = data['jmin'];
    if (data.containsKey('jmax')) awg['jmax'] = data['jmax'];
    if (data.containsKey('s1')) awg['s1'] = data['s1'];
    if (data.containsKey('s2')) awg['s2'] = data['s2'];
    if (data.containsKey('s3')) awg['s3'] = data['s3'];
    if (data.containsKey('s4')) awg['s4'] = data['s4'];
    if (data.containsKey('h1')) awg['h1'] = data['h1'];
    if (data.containsKey('h2')) awg['h2'] = data['h2'];
    if (data.containsKey('h3')) awg['h3'] = data['h3'];
    if (data.containsKey('h4')) awg['h4'] = data['h4'];
    if (data['i1'] != null) awg['i1'] = data['i1'];
    if (data['headerProtectionKey'] != null) {
      awg['header-protection-key'] = data['headerProtectionKey'];
    }
    if (data['contentPaddingAddition'] != null) {
      awg['content-padding-addition'] = data['contentPaddingAddition'];
    }
    if (data['rekeyAfterTime'] != null) {
      awg['rekey-after-time'] = data['rekeyAfterTime'];
    }
    if (data['rekeyTimeout'] != null) {
      awg['rekey-timeout'] = data['rekeyTimeout'];
    }
    if (data['rejectAfterTime'] != null) {
      awg['reject-after-time'] = data['rejectAfterTime'];
    }
    if (data['keepaliveTimeout'] != null) {
      awg['keepalive-timeout'] = data['keepaliveTimeout'];
    }
    if (data['maxHandshakeAttempts'] != null) {
      awg['max-handshake-attempts'] = data['maxHandshakeAttempts'];
    }
    if (data['randomTrailers'] != null &&
        (data['randomTrailers'] as String).isNotEmpty) {
      final v = (data['randomTrailers'] as String).toLowerCase();
      awg['random-trailers'] = v == 'on' || v == 'true' || v == '1';
    }
    if (data['disableCookies'] != null &&
        (data['disableCookies'] as String).isNotEmpty) {
      final v = (data['disableCookies'] as String).toLowerCase();
      awg['disable-cookies'] = v == 'on' || v == 'true' || v == '1';
    }
    if (awg.isNotEmpty) newProxy['amnezia-wg-option'] = awg;
  }
  if ((newProxy['server'] as String?)?.isEmpty == true) {
    newProxy.remove('server');
  }
  if ((newProxy['port'] ?? 0) == 0) {
    newProxy.remove('port');
  }
  if ((newProxy['ip'] as String?)?.isEmpty == true) {
    newProxy.remove('ip');
  }
  if (newProxy['pre-shared-key'] == null) {
    newProxy.remove('pre-shared-key');
  }
  return newProxy;
}

/// Строка-ссылка на прокси (scheme://...): vless://, warp://, awg:// и т.д.
final RegExp _proxyLinkSchemeRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://');

/// Парсит вставленный текст: INI-конфиг WG/AWG или список ссылок (по строке на
/// прокси). Возвращает список прокси-карт.
///
/// [droppedLog] — необязательный журнал отброшенного: строки, похожие на
/// ссылки на прокси, но упавшие в парсере (непарсимый протокол, битый
/// URI, нет узла/порта). Раньше всё это молча ловилось и терялось —
/// «разбор по узлам» показывал меньше нод, чем вернул сервер. Теперь
/// вызывающий может показать/записать причины (см. generator_view).
List<Map<String, dynamic>> parseManualInput(
  String? text, {
  List<String>? droppedLog,
}) {
  final proxies = <Map<String, dynamic>>[];
  if (text == null || text.trim().isEmpty) return proxies;

  final cleanText = text.replaceFirst(RegExp(r'^\uFEFF'), '');
  final lines = cleanText
      .split(RegExp(r'\r?\n'))
      .where((s) => s.trim().isNotEmpty)
      .toList();

  final hasIni = lines.any(
    (line) => line.trim().toLowerCase().startsWith('[interface]'),
  );

  if (hasIni) {
    var data = <String, dynamic>{};
    var section = '';
    for (var line in lines) {
      line = line.trim();
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) {
        continue;
      }
      // Ссылки на прокси (scheme://) внутри или рядом с INI не должны
      // попадать в key=value-разбор — их берёт общий проход ссылок ниже.
      if (_proxyLinkSchemeRe.hasMatch(line)) {
        continue;
      }
      if (line.startsWith('[') && line.endsWith(']')) {
        final newSection = line.substring(1, line.length - 1).toLowerCase();
        if (newSection == 'interface' &&
            section == 'peer' &&
            data['privateKey'] != null &&
            data['publicKey'] != null) {
          proxies.add(createWgProxy(data));
          data = {};
        }
        section = newSection;
        continue;
      }
      final eq = line.indexOf('=');
      if (eq == -1) continue;
      final key = line.substring(0, eq).trim();
      final value = line.substring(eq + 1).trim();
      final lk = key.toLowerCase();
      if (section == 'interface') {
        if (lk == 'privatekey') {
          data['privateKey'] = value;
        } else if (lk == 'address') {
          for (final addr in value.split(',')) {
            final ipOnly = addr.trim().split('/')[0].trim();
            if (!ipOnly.contains(':') && ipOnly.isNotEmpty) {
              data['ip'] ??= ipOnly;
            }
          }
        } else if (lk == 'dns') {
          data['dns'] = value;
        } else if (lk == 'mtu') {
          data['mtu'] = int.tryParse(value);
        } else if (lk == 's1') {
          data['s1'] = int.tryParse(value);
        } else if (lk == 's2') {
          data['s2'] = int.tryParse(value);
        } else if (lk == 's3') {
          data['s3'] = int.tryParse(value);
        } else if (lk == 's4') {
          data['s4'] = int.tryParse(value);
        } else if (lk == 'jc') {
          data['jc'] = int.tryParse(value);
        } else if (lk == 'jmin') {
          data['jmin'] = int.tryParse(value);
        } else if (lk == 'jmax') {
          data['jmax'] = int.tryParse(value);
        } else if (RegExp(r'^h[1-4]$').hasMatch(lk)) {
          data['h${lk[1]}'] = int.tryParse(value);
        } else if (lk == 'i1') {
          data['i1'] = value;
        } else if (lk == 'headerprotectionkey') {
          data['headerProtectionKey'] = value;
        } else if (lk == 'contentpaddingaddition') {
          data['contentPaddingAddition'] = value;
        } else if (lk == 'rekeyaftertime') {
          data['rekeyAfterTime'] = value;
        } else if (lk == 'rekeytimeout') {
          data['rekeyTimeout'] = value;
        } else if (lk == 'rejectaftertime') {
          data['rejectAfterTime'] = value;
        } else if (lk == 'keepalivetimeout') {
          data['keepaliveTimeout'] = value;
        } else if (lk == 'maxhandshakeattempts') {
          data['maxHandshakeAttempts'] = value;
        } else if (lk == 'randomtrailers') {
          data['randomTrailers'] = value;
        } else if (lk == 'disablecookies') {
          data['disableCookies'] = value;
        }
      } else if (section == 'peer') {
        if (lk == 'publickey') {
          data['publicKey'] = value;
        } else if (lk == 'endpoint') {
          if (value.startsWith('[')) {
            final match = RegExp(r'^\[(.+)\]:([0-9]+)$').firstMatch(value);
            if (match != null) {
              data['server'] = match.group(1);
              data['port'] = int.tryParse(match.group(2) ?? '') ?? 0;
            }
          } else {
            final lastColon = value.lastIndexOf(':');
            if (lastColon != -1) {
              data['server'] = value.substring(0, lastColon);
              data['port'] = int.tryParse(value.substring(lastColon + 1)) ?? 0;
            }
          }
        } else if (lk == 'allowedips') {
          data['allowedIPs'] = value;
        } else if (lk == 'persistentkeepalive') {
          final rangeMatch = RegExp(r'^(\d+)').firstMatch(value);
          data['keepalive'] = rangeMatch != null
              ? int.tryParse(rangeMatch.group(1) ?? '')
              : int.tryParse(value);
        } else if (lk == 'presharedkey') {
          data['psk'] = value;
        }
      }
    }
    if (data['privateKey'] != null && data['publicKey'] != null) {
      proxies.add(createWgProxy(data));
    }
  }

  // Ссылки разбираются ВСЕГДА, даже когда в тексте есть WG/AWG-INI.
  // Раньше здесь была ветка if/else: при наличии [Interface] все ссылки
  // из того же текста молча выбрасывались — конфиг «затирал» ноды,
  // добавленные ссылками/подпиской, а ссылки после конфига «не видели».
  for (final line in lines) {
    try {
      final proxy = parseProxyLink(line);
      if (proxy['name'] != null) proxies.add(proxy);
    } on Object catch (e) {
      // Строка не является ссылкой на прокси — пропускаем её.
      // Похожие на ссылки (scheme://) строки попадают в журнал
      // отброшенного: невидимая потеря нод хуже видимой.
      if (droppedLog != null && _proxyLinkSchemeRe.hasMatch(line.trim())) {
        droppedLog.add(
          '${line.trim().substring(0, line.trim().length.clamp(0, 120))} '
          '← ${e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '')}',
        );
      }
    }
  }
  return proxies;
}

// ---------------- Подписки ----------------

dynamic _yamlToPlain(dynamic node) {
  if (node is YamlMap) {
    // Поддержка merge-ключей "<<" (якоря вида base: &b / <<: *b):
    // сначала базовые ключи, затем собственные (они перекрывают базу).
    var base = <String, dynamic>{};
    final own = <String, dynamic>{};
    node.forEach((key, value) {
      final k = '$key';
      if (k == '<<') {
        final v = _yamlToPlain(value);
        if (v is Map<String, dynamic>) {
          base.addAll(v);
        } else if (v is List) {
          // По спецификации YAML в списке merge раньше — сильнее:
          // применяем с конца, чтобы первые элементы перекрывали последних.
          for (final item in v.reversed) {
            if (item is Map<String, dynamic>) base.addAll(item);
          }
        }
      } else {
        own[k] = _yamlToPlain(value);
      }
    });
    final out = <String, dynamic>{};
    out.addAll(base);
    out.addAll(own);
    return out;
  }
  if (node is YamlList) {
    return node.map(_yamlToPlain).toList();
  }
  return node;
}

/// Ошибка «YAML разобран, но прокси в нём нет» — не лечится фолбэками.
class _YamlNoProxiesException implements Exception {
  final String message;
  _YamlNoProxiesException(this.message);
  @override
  String toString() => message;
}

/// Готовит YAML-текст к разбору: BOM, неразрывные пробелы (NBSP с телефонов),
/// CRLF, «умные» кавычки, ведущие табы → пробелы.
String _sanitizeYamlText(String text) {
  var t = text;
  if (t.startsWith('\uFEFF')) t = t.substring(1);
  t = t
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll('\u00A0', ' ')
      .replaceAll('\u2028', ' ')
      .replaceAll('\u2029', ' ')
      .replaceAll('\u201C', '"')
      .replaceAll('\u201D', '"')
      .replaceAll('\u2018', "'")
      .replaceAll('\u2019', "'");
  final buf = <String>[];
  final leadingTabs = RegExp(r'^(\t+)');
  for (final line in t.split('\n')) {
    final m = leadingTabs.firstMatch(line);
    buf.add(
      m != null ? '  ' * m.group(1)!.length + line.substring(m.end) : line,
    );
  }
  return buf.join('\n');
}

/// Убирает «мусорные» строки нулевого отступа (обрывки прошлых вставок вида
/// `msq:&msq` перед YAML — не ключ, не элемент списка, не комментарий).
String _stripZeroIndentJunk(String text) {
  final colonKey = RegExp(r':(\s|$)');
  final out = <String>[];
  for (final line in text.split('\n')) {
    final trimmed = line.trim();
    final atZero =
        line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('\t');
    if (atZero &&
        !trimmed.startsWith('#') &&
        !trimmed.startsWith('-') &&
        !trimmed.startsWith('&') &&
        !trimmed.startsWith('!') &&
        trimmed != '---' &&
        !trimmed.startsWith('...') &&
        !colonKey.hasMatch(trimmed)) {
      continue; // строка без ключа — мусор, пропускаем
    }
    out.add(line);
  }
  return out.join('\n');
}

/// При ошибке «Duplicate mapping key» удаляет РАННЮЮ строку-дубликат
/// (последнее вхождение остаётся — так делают все генераторы конфигов).
String? _removeEarlierDuplicateLine(String text, Object error) {
  final m = RegExp(
    r'Error on line (\d+), column \d+: [^\n]*Duplicate mapping key',
  ).firstMatch(error.toString());
  if (m == null) return null;
  final lineNo = int.parse(m.group(1)!) - 1;
  final lines = text.split('\n');
  if (lineNo <= 0 || lineNo >= lines.length) return null;
  final dupLine = lines[lineNo];
  final dupIndent = dupLine.length - dupLine.trimLeft().length;
  final dupBody = dupLine.trimLeft();
  final dupColon = dupBody.indexOf(':');
  if (dupColon <= 0) return null;
  final dupKey = dupBody.substring(0, dupColon).trim();
  for (var i = lineNo - 1; i >= 0; i--) {
    final l = lines[i];
    final t = l.trimLeft();
    if (t.isEmpty) continue;
    final indent = l.length - t.length;
    if (indent < dupIndent) break;
    if (indent == dupIndent && t.startsWith('$dupKey:')) {
      final out = [...lines]..removeAt(i);
      return out.join('\n');
    }
  }
  return null;
}

/// Краткое описание ошибки YAML для сообщения пользователю.
String _shortYamlError(Object error) {
  final s = error.toString().split('\n').first.trim();
  return s.length > 300 ? '${s.substring(0, 300)}…' : s;
}

/// Чинит текст с «жёсткими» переносами внутри длинных значений (URL,
/// base64-ключи, списки): строка-продолжение (не ключ, не элемент списка,
/// не комментарий, не пустая) приклеивается к предыдущей строке.
/// Содержимое блочных скаляров (key: | / >) сохраняется как есть.
String _repairBrokenLines(String text) {
  final lines = text.split('\n');
  final keyRe = RegExp(r'^(\s*)([^\s#][^:]*)(:(\s|$))');
  final itemRe = RegExp(r'^(\s*)- ');
  final blockScalarRe = RegExp(r':[|>][-+\d]*\s*$');
  final out = <String>[];
  var blockScalarIndent = -1;
  for (final line in lines) {
    final t = line.trim();
    if (blockScalarIndent >= 0) {
      final indent = line.length - line.trimLeft().length;
      if (t.isEmpty || indent > blockScalarIndent) {
        out.add(line);
        continue;
      }
      blockScalarIndent = -1; // вышли из блочного скаляра
    }
    final isStructure =
        t.isEmpty ||
        t.startsWith('#') ||
        t == '---' ||
        t.startsWith('...') ||
        itemRe.hasMatch(line) ||
        keyRe.hasMatch(line);
    if (isStructure) {
      out.add(line);
      if (blockScalarRe.hasMatch(t)) {
        blockScalarIndent = line.length - line.trimLeft().length;
      }
      continue;
    }
    // строка-продолжение: приклеиваем к предыдущей без разделителя
    if (out.isNotEmpty) {
      out[out.length - 1] = out.last + t;
    } else {
      out.add(line);
    }
  }
  return out.join('\n');
}

/// IPv6-адрес: только шестнадцатеричные группы и двоеточия (2+ группы).
final _ipv6Re = RegExp(r'^([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}$');

bool _isIpv6String(String s) => _ipv6Re.hasMatch(s.trim());

/// Убирает IPv6 из разобранного прокси: ключ ipv6 и IPv6-адреса в
/// списках (dns и вложенные opts-карты на один уровень). Сервер не трогаем.
void _stripIpv6FromProxy(Map<String, dynamic> proxy) {
  proxy.remove('ipv6');
  for (final key in proxy.keys.toList()) {
    final value = proxy[key];
    if (value is List) {
      final filtered = value
          .where((e) => !(e is String && _isIpv6String(e)))
          .toList();
      if (filtered.length != value.length) proxy[key] = filtered;
    } else if (value is Map) {
      for (final k2 in value.keys.toList()) {
        final v2 = value[k2];
        if (v2 is List) {
          final filtered = v2
              .where((e) => !(e is String && _isIpv6String(e)))
              .toList();
          if (filtered.length != v2.length) value[k2] = filtered;
        }
      }
    }
  }
}

/// Достаёт список прокси из разобранного YAML-документа.
/// Элементы без type/server (битые, инфо-ноды) пропускаются; при
/// переданном [droppedLog] причина попадает в журнал отброшенного.
List<Map<String, dynamic>> _extractYamlProxies(
  dynamic doc, {
  List<String>? droppedLog,
}) {
  if (doc is! YamlMap || doc['proxies'] is! YamlList) {
    throw _YamlNoProxiesException('в YAML нет списка proxies');
  }
  final out = <Map<String, dynamic>>[];
  for (final item in (doc['proxies'] as YamlList)) {
    if (item is YamlMap) {
      final map = _yamlToPlain(item);
      if (map is Map<String, dynamic> &&
          map['type'] != null &&
          map['server'] != null) {
        map['name'] ??= 'proxy';
        _stripIpv6FromProxy(map);
        out.add(map);
      } else if (droppedLog != null) {
        droppedLog.add(
          'yaml-элемент без type/server: ${map.toString().substring(0, map.toString().length.clamp(0, 120))}',
        );
      }
    }
  }
  if (out.isEmpty) {
    throw _YamlNoProxiesException('в подписке нет валидных прокси');
  }
  return out;
}

/// «Спасательный» разбор: вынимает элементы всех блоков proxies: и парсит
/// каждый ОТДЕЛЬНО (с якорной преамбулой). Спасает конфиги с дубликатами
/// ключей (два блока proxies после склейки/апдейта), где package:yaml
/// отказывается парсить документ целиком.
List<Map<String, dynamic>> _salvageProxyItems(
  String text, {
  List<String>? droppedLog,
}) {
  final lines = text.split('\n');
  final keyProxies = RegExp(r'^proxies\s*:\s*(#.*)?$');
  final anchorDef = RegExp(r'^[^\s#-][^:]*:\s*&\S+');
  final itemStartRe = RegExp(r'^(\s*)- ');

  // 1) якорные определения верхнего уровня (key: &anchor + его блок)
  final preamble = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (anchorDef.hasMatch(lines[i])) {
      preamble.add(lines[i]);
      var j = i + 1;
      while (j < lines.length) {
        final t = lines[j];
        if (t.trim().isEmpty || t.startsWith(' ') || t.startsWith('\t')) {
          preamble.add(t);
          j++;
        } else {
          break;
        }
      }
      i = j - 1;
    }
  }
  final pre = preamble.isEmpty ? '' : "${preamble.join('\n')}\n";

  // 2) блоки proxies: → элементы → отдельный разбор каждого
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < lines.length; i++) {
    if (!keyProxies.hasMatch(lines[i])) continue;
    var j = i + 1;
    final block = <String>[];
    while (j < lines.length) {
      final t = lines[j];
      // элементы списка могут быть на отступе 0 (- name: ...) — тоже часть блока
      if (t.trim().isEmpty ||
          t.startsWith(' ') ||
          t.startsWith('\t') ||
          itemStartRe.hasMatch(t)) {
        block.add(t);
        j++;
      } else {
        break;
      }
    }
    // режем блок на элементы по '- ' на уровне первого элемента
    var itemStart = -1;
    var itemIndent = -1;
    final items = <String>[];
    for (var k = 0; k < block.length; k++) {
      final m = itemStartRe.firstMatch(block[k]);
      if (m != null) {
        final indent = m.group(1)!.length;
        if (itemStart < 0) {
          itemStart = k;
          itemIndent = indent;
        } else if (indent == itemIndent) {
          items.add(block.sublist(itemStart, k).join('\n'));
          itemStart = k;
        }
      }
    }
    if (itemStart >= 0) items.add(block.sublist(itemStart).join('\n'));
    for (final item in items) {
      try {
        final doc = loadYaml('${pre}__salvage__:\n$item');
        if (doc is YamlMap && doc['__salvage__'] is YamlList) {
          for (final node in (doc['__salvage__'] as YamlList)) {
            if (node is YamlMap) {
              final map = _yamlToPlain(node);
              if (map is Map<String, dynamic> &&
                  map['type'] != null &&
                  map['server'] != null) {
                map['name'] ??= 'proxy';
                _stripIpv6FromProxy(map);
                out.add(map);
              }
            }
          }
        }
      } on Object catch (e) {
        // битый элемент — пропускаем, но не молча
        droppedLog?.add('битый yaml-элемент: $e');
      }
    }
    i = j - 1;
  }
  return out;
}

/// Разбирает clash-YAML подписку: извлекает список proxies.
///
/// Устойчив к типичным «битым» вставкам: сначала санитизация (BOM, NBSP,
/// табы, умные кавычки), затем удаление мусорных строк перед YAML, затем
/// хирургия дубликатов ключей, затем мультидокументный разбор. Если не
/// помогло ничего — бросает ошибку С ДЕТАЛЯМИ package:yaml (строка/столбец).
List<Map<String, dynamic>> parseYamlSubscription(
  String text, {
  List<String>? droppedLog,
}) {
  final sanitized = _sanitizeYamlText(text);
  final repaired = _repairBrokenLines(sanitized);
  final variants = <String>[sanitized];
  if (repaired != sanitized) variants.add(repaired);
  final strippedRepaired = _stripZeroIndentJunk(repaired);
  if (strippedRepaired != repaired && !variants.contains(strippedRepaired)) {
    variants.add(strippedRepaired);
  }
  final strippedSanitized = _stripZeroIndentJunk(sanitized);
  if (strippedSanitized != sanitized && !variants.contains(strippedSanitized)) {
    variants.add(strippedSanitized);
  }

  Object? firstError;
  for (final variant in variants) {
    var current = variant;
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        return _extractYamlProxies(loadYaml(current), droppedLog: droppedLog);
      } on _YamlNoProxiesException {
        rethrow;
      } on Object catch (e) {
        firstError ??= e;
        // Дубликаты ключей и мультидокументные вставки: сначала
        // спасение по-элементно, затем хирургия (удаление раннего дубля).
        if (e.toString().contains('Duplicate mapping key') ||
            e.toString().contains('Only expected one document')) {
          final salvaged = _salvageProxyItems(current, droppedLog: droppedLog);
          if (salvaged.isNotEmpty) return salvaged;
        }
        final patched = _removeEarlierDuplicateLine(current, e);
        if (patched == null || patched == current) break;
        current = patched;
      }
    }
    // Мультидокументный YAML (несколько блоков через ---).
    try {
      final merged = <Map<String, dynamic>>[];
      for (final doc in loadYamlStream(current)) {
        merged.addAll(_extractYamlProxies(doc, droppedLog: droppedLog));
      }
      if (merged.isNotEmpty) return merged;
    } on Object {
      // остаёмся с первой ошибкой
    }
  }
  if (firstError != null) {
    throw Exception('невалидный YAML — ${_shortYamlError(firstError)}');
  }
  throw Exception('в YAML не найдено прокси');
}

/// Разбирает тело подписки: clash-YAML, base64 (v2ray) или список ссылок.
/// [droppedLog] — необязательный журнал отброшенного (см. parseManualInput
/// и _extractYamlProxies): строки/элементы, которые сервер прислал, но
/// парсер разобрать не смог.
List<Map<String, dynamic>> parseSubscriptionBody(
  String body, {
  List<String>? droppedLog,
}) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    throw Exception('сервер вернул пустой ответ');
  }
  // HTML-страница вместо подписки (истёкшая ссылка, капча, ошибка сервера).
  if (RegExp(
    r'^<!DOCTYPE|^<html|^[\s\r\n]*<(html|body|div|head|script)',
    caseSensitive: false,
  ).hasMatch(trimmed)) {
    throw Exception(
      'сервер вернул HTML-страницу вместо подписки — проверьте срок действия ссылки',
    );
  }
  // v2ray-JSON (массив Xray-конфигов — формат панелей для happ/v2raytun/INCY)
  final v2rayJson = tryParseV2rayJsonSubscription(trimmed);
  if (v2rayJson != null) {
    return v2rayJson;
  }
  // Clash YAML (в т.ч. с мусором до/после — parseYamlSubscription сам справится)
  if (RegExp(r'^\s*proxies\s*:', multiLine: true).hasMatch(trimmed)) {
    return parseYamlSubscription(trimmed, droppedLog: droppedLog);
  }
  // Base64 (v2ray-подписка)
  final decoded = tryDecodeBase64(trimmed);
  if (decoded != null) {
    if (RegExp(r'proxies\s*:').hasMatch(decoded)) {
      return parseYamlSubscription(decoded, droppedLog: droppedLog);
    }
    final inner = parseManualInput(decoded, droppedLog: droppedLog);
    if (inner.isNotEmpty) return inner;
  }
  // Простой список ссылок
  final direct = parseManualInput(trimmed, droppedLog: droppedLog);
  if (direct.isNotEmpty) return direct;
  throw Exception('не удалось распознать содержимое (нет proxies или ссылок)');
}

// ---------------- Дедупликация ----------------

/// Дедупликация распознанных прокси + уникализация имён.
///
/// Дубликат — полностью идентичная нода (все поля, включая имя):
/// подписки часто отдают одну и ту же ссылку много раз подряд.
/// Ноды же с одним сервером и учёткой, но РАЗНЫМИ ярлыками — разные:
/// панель за одним адресом прячет разные выходы/маршруты, а ядро в
/// provider-режиме показывает их все. Прежний ключ (тип|сервер|порт|
/// учётка) схлопывал такие ноды: 505 ссылок подписки превращались в
/// 44 — «парс на ноды» показывал в разы меньше, чем «провайдером».
/// Теперь ключ — полная сериализация ноды.
///
/// Имена в итоговом списке обязаны быть уникальными (mihomo
/// идентифицирует прокси по имени, дубликат имени ломает конфиг) —
/// коллизии разрешает ensureUniqueNames («имя-1», «имя-2»…), та же
/// конвенция, что у сборщика конфига и «мёртвых нод».
List<Map<String, dynamic>> uniqueProxies(List<Map<String, dynamic>> proxies) {
  final seen = <String>{};
  final unique = <Map<String, dynamic>>[];
  for (final p in proxies) {
    String key;
    try {
      key = jsonEncode(p);
    } on Object {
      // Нестандартное значение в полях — дедуп для этой ноды пропускаем.
      key = 'raw-${unique.length}';
    }
    if (seen.contains(key)) continue;
    seen.add(key);
    unique.add(p);
  }
  ensureUniqueNames(unique);
  return unique;
}

void ensureUniqueNames(List<Map<String, dynamic>> proxies) {
  final names = <String>{};
  for (final p in proxies) {
    var name = p['name'] as String?;
    if (name == null || name.isEmpty) {
      name = 'proxy-${_randomSuffix(6)}';
    }
    var newName = name;
    var counter = 1;
    while (names.contains(newName)) {
      newName = '$name-${counter++}';
    }
    p['name'] = newName;
    names.add(newName);
  }
}

// ---------------- Union подписок с разных UA ----------------

/// UA, под которым панели отдают ПОЛНЫЙ список нод. Панели режут
/// подписку по User-Agent: v2ray-семейству (и подменным пресетам
/// приложения — Happ/v2RayTun/Incy) отдаётся список без части
/// протоколов (наблюдение: у RU-панели пропадал tuic-узел), sing-box —
/// список без vless-транспорта xhttp. clash-семейству отдаётся полный
/// clash-YAML. Константа — единая точка правки, если у конкретной
/// панели полный список под другим UA (кастомный UA в настройках
/// подмены перекрывает его при скачивании, но не в probe — probe
/// всегда сверяет подменный UA с этим).
const String kGeneratorFullListUa = 'clash.meta/1.19.0';

/// Список UA, под которыми панели отдают полный список нод (точка
/// объединения ответов). Полный список НЕ один: панели режут подписку
/// и внутри clash-семейства (наблюдение на тестовой панели: под
/// «clash.meta» приходят ноды Mieru, которых нет у
/// FlClash/ClashMetaForAndroid, а под FlClash/ClashMetaForAndroid —
/// VLESS PQ/CDN, которых нет у clash.meta; v2ray-семейству отдаётся
/// plain-список ссылок). Объединение ответов под всеми UA списка даёт
/// ВСЕ узлы панели — и с подменой, и без неё. Литерал FlClash-UA
/// дублирует packageInfo.ua (lib/common/package.dart) — generator_core
/// не тянет Flutter-зависимости; v2rayNG — зеркало
/// kSubSpoofFallbackUa (lib/models/sub_spoof.dart).
const List<String> kGeneratorProbeUas = [
  kGeneratorFullListUa,
  'FlClash/ClashMetaForAndroid/2.11.33.Bettbox',
  'v2rayNG/1.9.16',
];

/// Совпадение UA с точностью до регистра и пробелов по краям.
bool sameGeneratorUa(String a, String b) =>
    a.trim().toLowerCase() == b.trim().toLowerCase();

/// Ключ идентичности ноды для union списков, скачанных под разными
/// UA: тип + сервер + порт + имя. Имя входит намеренно: панель за
/// одним адресом может прятать разные выходы под разными ярлыками
/// (см. uniqueProxies). Учётные данные (uuid/password) в ключ НЕ
/// входят: панели привязывают их к устройству и выдают РАЗНЫЕ
/// значения одного и того же узла под разными device-отпечатками
/// (наблюдение: один и тот же vless-узел под тремя подменными
/// пресетами пришёл с тремя разными uuid). Ключ с учёткой развёл бы
/// каждую ноду на дубликаты; при совпадении ключа побеждает список
/// primary — его учётка привязана к выбранному пользователем клиенту.
String proxyIdentityKey(Map<String, dynamic> p) {
  return '${p['type']}|${p['server']}|${p['port']}|${p['name']}';
}

/// Union двух списков нод, полученных с разными UA. Порядок: сначала
/// все ноды primary (как есть, с возможными внутренними дубликатами —
/// их убирает uniqueProxies), затем из secondary только те, чей ключ
/// [proxyIdentityKey] ещё не встречался. Так подменный список
/// сохраняет свой порядок, а из полного списка добавляются только
/// потерянные панелью ноды.
List<Map<String, dynamic>> unionProxyLists(
  List<Map<String, dynamic>> primary,
  List<Map<String, dynamic>> secondary,
) {
  final seen = <String>{};
  for (final p in primary) {
    seen.add(proxyIdentityKey(p));
  }
  final out = List.of(primary);
  for (final p in secondary) {
    final k = proxyIdentityKey(p);
    if (seen.contains(k)) continue;
    seen.add(k);
    out.add(p);
  }
  return out;
}

// ---------------- Сборка конфига ----------------

class GeneratorChains {
  /// Каждая цепочка — упорядоченный список имён прокси (A -> B -> C).
  final List<List<String>> chains;
  const GeneratorChains({this.chains = const []});
}

class GeneratorParams {
  final String urlTest;
  final String defaultNameserver;
  final String nameserver;
  final String proxyServerNameserver;
  final String? mtu;
  /// TUN-стек в собранном конфиге: mips / gvisor / system / mixed.
  /// mips — стек mihomo IP stack (mipstack): в текущем ядре он заведён
  /// только внутри WireGuard/OpenVPN/Masque/ZeroTier-нод, поэтому на
  /// выгрузке в ядро его заменяет gvisor (getRealTun в clash_config.dart
  /// и state.dart), а при сохранении профиля mips → gvisor делает
  /// normalizeMipsStackConfig (utils.dart): парсер ядра (config.Parse /
  /// UnmarshalRawConfig) отбивает литеральный mips как
  /// «invalid tun stack».
  final String? tunStack;
  final bool providerMode;
  final String providerUrl;
  /// Режим provider: exclude-filter основного провайдера 'subscription'.
  /// В форме не отображается; заполняется синхронизацией при удалении
  /// мёртвых нод (dead_nodes), чтобы «Пересобрать» не вернул вырезанные
  /// ноды. Пусто — фильтра нет.
  final String providerExclude;
  final int providerInterval;
  /// Provider-режим: свой User-Agent основного провайдера. Заполняется
  /// probe-сверкой на этапе сборки: если панель под подменным UA режет
  /// список (обнаружено сравнение с kGeneratorFullListUa), провайдер
  /// получает собственный header с полным UA — state.dart уважает свой
  /// header и НЕ вписывает туда подмену. Пусто — провайдер без своего
  /// UA (подмена инжектируется при применении профиля, как раньше).
  final String providerUa;
  /// UA-решения для подписок резерва: url → User-Agent. Аналог
  /// [providerUa] для раздела 8; отсутствие url в карте — без своего UA.
  final Map<String, String> reserveUas;
  // Заголовки подмены клиента (UA / X-Hwid / device) в параметры
  // генератора НЕ входят как ДЕФОЛТ: подмена — настройка приложения
  // (Настройки → Общие → «Подмена клиента подписок»), применяется
  // ко всем http-провайдерам при применении профиля (state.dart) и к
  // клиентским скачиваниям подписок (request.dart / profile.dart).
  // Исключение — поля выше: явное probe-решение «панель режет список
  // под подменным UA», свой header уважается state.dart.
  final List<Map<String, dynamic>> proxies;
  final List<List<String>> chains;
  /// Включённые категории правил (см. kSelectableCategories); «base»
  /// всегда добавляется независимо от этого списка.
  final List<String> ruleCategories;
  final List<String> servicePresets;
  final List<String> cdnPresets;
  final bool ruUnblock;
  final List<Map<String, String>> customRules;
  /// --- Резерв (fallback) ---
  /// Включить блок резерва: группа «🆘 Резерв» + proxy-providers.
  final bool reserveEnabled;
  /// Подписки резерва: {url, interval}; порядок списка = приоритет.
  final List<Map<String, String>> reserveSubscriptions;
  /// Основная нода (приоритет 1); имя должно совпадать с одной из
  /// proxies, иначе молча пропускается. '' — не использовать.
  final String reservePrimaryNode;
  /// Интервал активных health-check подписок, сек.
  final int reserveHealthInterval;

  const GeneratorParams({
    required this.urlTest,
    required this.defaultNameserver,
    required this.nameserver,
    required this.proxyServerNameserver,
    this.mtu,
    this.tunStack,
    this.providerMode = false,
    this.providerUrl = '',
    this.providerExclude = '',
    this.providerInterval = 86400,
    this.providerUa = '',
    this.reserveUas = const {},
    required this.proxies,
    this.chains = const [],
    this.ruleCategories = kSelectableCategories,
    this.servicePresets = const [],
    this.cdnPresets = const [],
    this.ruUnblock = true,
    this.customRules = const [],
    this.reserveEnabled = false,
    this.reserveSubscriptions = const [],
    this.reservePrimaryNode = '',
    this.reserveHealthInterval = 300,
  });
}

// ---------------- Маркер генераторного конфига ----------------
//
// Каждый конфиг, собранный генератором, получает в шапку YAML две
// строки-комментария: признак «собран генератором» и полный JSON
// параметров сборки. Ядро mihomo игнорирует YAML-комментарии, а
// utils.patchYamlConfig (прогоняется при каждом сохранении профиля)
// их не меняет — значит маркер переживает валидацию и бэкапы.
// Наличие маркера = профиль можно «Пересобрать» одним тапом: параметры
// достаются из шапки, прогоняются через актуальный buildConfig и
// результат заменяет содержимое того же профиля (ID не меняется —
// выбранная нода, кэш выбора и настройки профиля сохраняются).
// Удаление мёртвых нод (dead_nodes.dart) синхронизирует params с
// внесённым удалением (proxies/exclude подписок/providerExclude) и
// перезаписывает шапку — иначе «Пересобрать» вернул бы мёртвые ноды.

const String kGeneratorMarkerLine = '# bettboxr-generator v1';

/// Имя группы резерва (fallback), генерируемой при включённом разделе
/// «Резерв». Вставляется первой в список «🛡️ VPN», чтобы стать
/// выбором по умолчанию.
const String kReserveGroupName = '🆘 Резерв';

const String kGeneratorParamsPrefix = '# bettboxr-params: ';

/// Обратимая сериализация параметров генератора в JSON.
Map<String, dynamic> generatorParamsToJson(GeneratorParams p) => {
  'urlTest': p.urlTest,
  'defaultNameserver': p.defaultNameserver,
  'nameserver': p.nameserver,
  'proxyServerNameserver': p.proxyServerNameserver,
  'mtu': p.mtu,
  'tunStack': p.tunStack,
  'providerMode': p.providerMode,
  'providerExclude': p.providerExclude,
  'providerUrl': p.providerUrl,
  'providerInterval': p.providerInterval,
  'providerUa': p.providerUa,
  'reserveUas': p.reserveUas,
  'proxies': p.proxies,
  'chains': p.chains,
  'ruleCategories': p.ruleCategories,
  'servicePresets': p.servicePresets,
  'cdnPresets': p.cdnPresets,
  'ruUnblock': p.ruUnblock,
  'customRules': p.customRules,
  'reserveEnabled': p.reserveEnabled,
  'reserveSubscriptions': p.reserveSubscriptions,
  'reservePrimaryNode': p.reservePrimaryNode,
  'reserveHealthInterval': p.reserveHealthInterval,
};

List<Map<String, dynamic>> _jsonMapList(dynamic v) => v is List
    ? v.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
    : const <Map<String, dynamic>>[];

List<List<String>> _jsonStrListList(dynamic v) => v is List
    ? v
          .map(
            (e) => e is List ? e.map((x) => '$x').toList() : <String>[],
          )
          .toList()
    : const <List<String>>[];

List<String> _jsonStrList(dynamic v) =>
    v is List ? v.map((e) => '$e').toList() : const <String>[];

List<Map<String, String>> _jsonStrMapList(dynamic v) => v is List
    ? v
          .whereType<Map>()
          .map((e) => e.map((k, val) => MapEntry('$k', '$val')))
          .toList()
    : const <Map<String, String>>[];

/// Восстановление параметров из JSON, записанного
/// [generatorParamsToJson]. Недостающие поля заменяются дефолтами
/// конструктора, так что старые маркеры остаются совместимыми с новыми
/// версиями генератора.
GeneratorParams generatorParamsFromJson(Map<String, dynamic> json) {
  return GeneratorParams(
    urlTest: json['urlTest'] as String? ?? '',
    defaultNameserver: json['defaultNameserver'] as String? ?? '',
    nameserver: json['nameserver'] as String? ?? '',
    proxyServerNameserver: json['proxyServerNameserver'] as String? ?? '',
    mtu: json['mtu'] as String?,
    tunStack: json['tunStack'] as String?,
    providerMode: json['providerMode'] as bool? ?? false,
    providerExclude: json['providerExclude'] as String? ?? '',
    providerUrl: json['providerUrl'] as String? ?? '',
    providerInterval: json['providerInterval'] as int? ?? 86400,
    providerUa: json['providerUa'] as String? ?? '',
    reserveUas: json['reserveUas'] is Map
        ? (json['reserveUas'] as Map)
              .map((k, v) => MapEntry('$k', '$v'))
        : const {},
    proxies: _jsonMapList(json['proxies']),
    chains: _jsonStrListList(json['chains']),
    ruleCategories: _jsonStrList(json['ruleCategories']),
    servicePresets: _jsonStrList(json['servicePresets']),
    cdnPresets: _jsonStrList(json['cdnPresets']),
    ruUnblock: json['ruUnblock'] as bool? ?? true,
    customRules: _jsonStrMapList(json['customRules']),
    reserveEnabled: json['reserveEnabled'] as bool? ?? false,
    reserveSubscriptions: _jsonStrMapList(json['reserveSubscriptions']),
    reservePrimaryNode: json['reservePrimaryNode'] as String? ?? '',
    reserveHealthInterval: json['reserveHealthInterval'] as int? ?? 300,
  );
}

/// Дописывает в шапку собранного YAML маркер с параметрами сборки.
/// JSON кодируется одной строкой (jsonEncode не выпускает переводов
/// строки), поэтому маркер всегда занимает ровно одну строку.
String embedGeneratorMarker(String yaml, GeneratorParams p) {
  final json = jsonEncode(generatorParamsToJson(p));
  return '$kGeneratorMarkerLine\n$kGeneratorParamsPrefix$json\n$yaml';
}

/// Достаёт параметры сборки из шапки конфига. Возвращает null, если
/// маркера нет (конфиг создан не генератором или шапка повреждена).
/// Сканируются только строки до первого содержимого: маркер обязан
/// находиться в начале файла, иначе конфиг считаем не-генераторным.
GeneratorParams? extractGeneratorParams(String content) {
  try {
    for (final rawLine in content.split('\n')) {
      final line = rawLine.trimLeft();
      if (line.isEmpty) continue;
      if (!line.startsWith('#')) return null;
      if (line.startsWith(kGeneratorParamsPrefix)) {
        final decoded = jsonDecode(
          line.substring(kGeneratorParamsPrefix.length).trim(),
        );
        if (decoded is Map<String, dynamic>) {
          return generatorParamsFromJson(decoded);
        }
        return null;
      }
    }
  } catch (_) {}
  return null;
}

/// Извлекает текстовый блок `proxies:` из YAML конфига. Используется при
/// открытии готового профиля в генераторе: блок подставляется в поле
/// «Источники прокси» как локальный текст, поэтому ноды отображаются,
/// переживают правку текста и повторное нажатие «Разобрать» (те же
/// правила захвата блока, что в _salvageProxyItems: элементы могут
/// стоять на любом отступе, верхнеуровневый ключ завершает блок).
/// Возвращает '' если блока нет или он не содержит элементов.
String extractProxiesYamlBlock(String yaml) {
  final lines = yaml.split('\n');
  final keyProxies = RegExp(r'^proxies\s*:\s*(#.*)?$');
  final itemStartRe = RegExp(r'^(\s*)- ');
  var start = -1;
  for (var i = 0; i < lines.length; i++) {
    if (keyProxies.hasMatch(lines[i])) {
      start = i;
      break;
    }
  }
  if (start < 0) return '';
  final block = <String>['proxies:'];
  for (var i = start + 1; i < lines.length; i++) {
    final t = lines[i];
    if (t.trim().isEmpty ||
        t.startsWith(' ') ||
        t.startsWith('\t') ||
        itemStartRe.hasMatch(t)) {
      block.add(t);
    } else {
      break;
    }
  }
  while (block.isNotEmpty && block.last.trim().isEmpty) {
    block.removeLast();
  }
  if (block.length <= 1) return '';
  return block.join('\n');
}

const Map<String, List<String>> _kRequiredFields = {
  'vless': ['uuid'],
  'trojan': ['password'],
  'ss': ['cipher', 'password'],
  'hysteria2': ['password'],
  'tuic': ['uuid', 'password'],
  'anytls': ['password'],
  'masque': ['server', 'port', 'private-key'],
  'hysteria': [],
  'vmess': ['uuid'],
  'ssr': ['cipher', 'password', 'obfs', 'protocol'],
  'socks5': [],
  'http': [],
  'wireguard': ['private-key'],
};

List<Map<String, dynamic>> _buildProxyList(List<Map<String, dynamic>> parsed) {
  final proxyList = <Map<String, dynamic>>[];
  for (final proxy in parsed) {
    final type = proxy['type'] as String? ?? '';
    final req = _kRequiredFields[type] ?? const [];
    var ok = true;
    for (final f in req) {
      final val = proxy[f];
      if (val == null || val == '' || (val is String && val.trim().isEmpty)) {
        ok = false;
        break;
      }
    }
    if (ok) {
      final clean = <String, dynamic>{};
      proxy.forEach((k, v) {
        if (v != null && v != '') clean[k] = v;
      });
      proxyList.add(clean);
    }
  }
  return proxyList;
}

/// Порт generateFullYaml из веб-генератора (режим static + provider).
String buildConfig(GeneratorParams p) {
  final urlTest = p.urlTest.trim().isEmpty
      ? 'http://detectportal.firefox.com/success.txt'
      : p.urlTest.trim();
  final defaultNS = p.defaultNameserver.trim().isEmpty
      ? kDefaultDnsValues['defaultNameserver'] as String
      : p.defaultNameserver.trim();
  final nameserver = p.nameserver.trim().isEmpty
      ? kDefaultDnsValues['nameserver'] as String
      : p.nameserver.trim();
  final proxyNS = p.proxyServerNameserver.trim().isEmpty
      ? kDefaultDnsValues['proxyServerNameserver'] as String
      : p.proxyServerNameserver.trim();

  final dnsObj = <String, dynamic>{
    'enable': true,
    'ipv6': false,
    // DNS-запросы тоже проходят через правила: без respect-rules ядро
    // диалит все DNS напрямую с устройства, и nameserver-policy для
    // заблокированных резолверов не работает как задумано.
    'respect-rules': true,
    'default-nameserver': defaultNS
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(),
    // Прямые DNS только РФ-доступные: Google (8.8.8.8) на прямом канале
    // в РФ нестабилен и тянет за собой таймауты при старте.
    'direct-nameserver': ['77.88.8.8#DIRECT', '77.88.8.1#DIRECT'],
    'nameserver': nameserver
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(),
    'nameserver-policy': {
      // Домены обновлений списков — через РФ-доступный DoT, иначе первый
      // старт без VPN не сможет скачать rule-providers.
      'raw.githubusercontent.com,cdn.jsdelivr.net,github.com': [
        'tls://77.88.8.8#DIRECT',
        'tls://77.88.8.1#DIRECT',
      ],
      // RU-домены — через Яндекс-DoT напрямую: быстрый и доступный.
      'rule-set:category-ru,whitelist,ru-apps': [
        'tls://77.88.8.8#DIRECT',
        'tls://77.88.8.1#DIRECT',
      ],
    },
    'prefer-h3': false,
    'proxy-server-nameserver': proxyNS
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(),
    'use-hosts': true,
    'use-system-hosts': true,
    'enhanced-mode': 'redir-host',
  };

  // --- прокси ---
  var proxyList = <Map<String, dynamic>>[];
  if (!p.providerMode) {
    proxyList = _buildProxyList(p.proxies);
  }
  ensureUniqueNames(proxyList);

  // --- цепочки (dialer-proxy) ---
  final chainProxyNames = <String>[];
  for (final chainNames in p.chains) {
    if (chainNames.length < 2) continue;
    final originals = <Map<String, dynamic>>[];
    for (final name in chainNames) {
      for (final proxy in proxyList) {
        if (proxy['name'] == name) {
          originals.add(proxy);
          break;
        }
      }
    }
    if (originals.length < 2) continue;
    var prevName = originals[0]['name'] as String;
    for (var i = 1; i < originals.length; i++) {
      final orig = originals[i];
      final newName = '${orig['name']}_via_$prevName';
      final copy = <String, dynamic>{};
      orig.forEach((k, v) {
        if (k != 'dialer-proxy' && v != null && v != '') copy[k] = v;
      });
      copy['name'] = newName;
      copy['dialer-proxy'] = prevName;
      final orderedCopy = <String, dynamic>{
        'name': copy['name'],
        'type': copy['type'],
        'dialer-proxy': copy['dialer-proxy'],
      };
      copy.forEach((k, v) {
        if (k != 'name' && k != 'type' && k != 'dialer-proxy') {
          orderedCopy[k] = v;
        }
      });
      proxyList.add(orderedCopy);
      chainProxyNames.add(newName);
      prevName = newName;
    }
  }

  // --- группы ---
  final groups = jsonDecode(jsonEncode(kProxyGroups)) as List<dynamic>;
  for (final g in groups) {
    if (g is Map<String, dynamic> && g['name'] == '🛡️ VPN') {
      final vpnProxies = (g['proxies'] as List).cast<String>().toList();
      for (final name in chainProxyNames) {
        if (!vpnProxies.contains(name)) vpnProxies.add(name);
      }
      g['proxies'] = vpnProxies;
    }
    if (g is Map<String, dynamic> && g['name'] == '⚡️ Авто') {
      g['url'] = urlTest;
    }
  }

  // --- резерв (fallback): «🆘 Резерв» + proxy-providers подписок ---
  // Статические ноды всегда идут в цепочке первыми (в порядке списка),
  // затем ноды подписок по порядку; выбранная «основная нода» становится
  // приоритетом 1. Fallback берёт первую живую. Цепочки (dialer-proxy)
  // в резерв не попадают — они для ручного выбора в «🛡️ VPN». В режиме
  // provider статических нод нет — приоритет начинается с первой
  // подписки. Правила не трогаются: группа доступна через выбор
  // в «🛡️ VPN».
  final reserveProviders = <String, dynamic>{};
  if (p.reserveEnabled) {
    final healthInterval = p.reserveHealthInterval > 0
        ? p.reserveHealthInterval
        : 300;
    final reserveProxies = <String>[];
    final chainNames = chainProxyNames.toSet();
    final staticNames = proxyList
        .map((proxy) => '${proxy['name']}')
        .where((name) => !chainNames.contains(name))
        .toList();
    final primary = p.reservePrimaryNode.trim();
    if (primary.isNotEmpty && staticNames.contains(primary)) {
      reserveProxies.add(primary);
    }
    for (final name in staticNames) {
      if (!reserveProxies.contains(name)) reserveProxies.add(name);
    }
    var subIndex = 0;
    for (final sub in p.reserveSubscriptions) {
      final url = (sub['url'] ?? '').trim();
      if (url.isEmpty) continue;
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        throw Exception(
          'Резерв: URL подписки должен начинаться '
          'с http:// или https://',
        );
      }
      subIndex++;
      final name = 'sub$subIndex';
      final parsed = int.tryParse((sub['interval'] ?? '').trim());
      // exclude-filter: regex по имени ноды; совпавшие выкидываются
      // ещё на разборе подписки (мусор, инфо-ноды, «剩余/expire» и т.п.).
      final exclude = (sub['exclude'] ?? '').trim();
      // UA-решение probe-сверки (как providerUa): панель режет список
      // под подменным UA — подписке резерва вписан свой полный UA.
      final reserveUa = (p.reserveUas[url] ?? '').trim();
      reserveProviders[name] = <String, dynamic>{
        'type': 'http',
        'url': url,
        'interval': parsed != null && parsed > 0 ? parsed : 86400,
        'path': './provider/reserve_$name.yaml',
        if (exclude.isNotEmpty) 'exclude-filter': exclude,
        if (reserveUa.isNotEmpty)
          'header': {
            'User-Agent': [reserveUa],
          },
        // Аналогично основному провайдеру: выравнивает поведение
        // панелей с self-signed сертификатами между режимами.
        'override': {'skip-cert-verify': true},
        'health-check': {
          'enable': true,
          'url': urlTest,
          'interval': healthInterval,
        },
      };
      // ВАЖНО: ключ провайдера (sub1..subN) попадает только в 'use'.
      // В 'proxies' группы могут быть только имена реально существующих
      // нод/групп: ссылка на неизвестное имя валит запуск ядра.
    }
    if (reserveProviders.isEmpty) {
      throw Exception(
        'Резерв: добавьте хотя бы одну подписку с непустым URL',
      );
    }
    final reserveGroup = <String, dynamic>{
      'name': kReserveGroupName,
      'type': 'fallback',
      if (reserveProxies.isNotEmpty) 'proxies': reserveProxies,
      'use': reserveProviders.keys.toList(),
      'url': urlTest,
      'interval': healthInterval,
    };
    final vpnIndex = groups.indexWhere(
      (g) => g is Map<String, dynamic> && g['name'] == '🛡️ VPN',
    );
    if (vpnIndex != -1) {
      final vpn = groups[vpnIndex] as Map<String, dynamic>;
      final vpnProxies = (vpn['proxies'] as List).cast<String>().toList();
      // Дефолтный выбор группы «🛡️ VPN» — первая нода в списке.
      vpnProxies.insert(0, kReserveGroupName);
      vpn['proxies'] = vpnProxies;
    }
    final autoIndex = groups.indexWhere(
      (g) => g is Map<String, dynamic> && g['name'] == '⚡️ Авто',
    );
    groups.insert(
      autoIndex != -1 ? autoIndex + 1 : groups.length,
      reserveGroup,
    );
    // Подписочные ноды не заливаются во все списки: в «⚡️ Авто» и
    // сервисных группах остаются только статические ноды; провайдерные
    // доступны в «🛡️ VPN» и «🆘 Резерв». Без статических нод (режим
    // provider) include-all остаётся — иначе группы опустеют.
    if (proxyList.isNotEmpty) {
      for (final g in groups) {
        if (g is! Map<String, dynamic>) continue;
        if (g['name'] == '🛡️ VPN') continue;
        if (g['include-all'] == true) {
          g.remove('include-all');
          g['include-all-proxies'] = true;
        }
      }
    }
  }

  // --- rule-providers и правила (категорный универсальный набор) ---
  // Провайдеры набираются из включённых категорий/пресетов; правила
  // добавляются в жёстком порядке (категории по kCategoryOrder, пресеты
  // сервисов — между «играми» и «ru», см. ниже) и ссылаться могут
  // только на уже добавленных провайдеров.
  final ruleProviders = <String, dynamic>{};
  void addProviders(Iterable<dynamic> names) {
    for (final name in names) {
      final key = '$name';
      final def = kRuleProviders[key];
      if (def == null) continue;
      ruleProviders[key] = jsonDecode(jsonEncode(def)) as Map<String, dynamic>;
    }
  }

  void addRules(List<dynamic> rules, List<String> target) {
    for (final rule in rules.cast<String>()) {
      if (rule.startsWith('RULE-SET,')) {
        final parts = rule.split(',');
        if (parts.length >= 2 &&
            !ruleProviders.containsKey(parts[1].trim())) {
          continue;
        }
      }
      target.add(rule);
    }
  }

  final activeRules = <String>[];
  // 1) База (киллсвитч, приватные сети) — всегда.
  final baseCategory = kRuleCategories['base'];
  if (baseCategory != null) {
    addProviders((baseCategory['providers'] as List<dynamic>?) ?? const []);
    addRules(
      (baseCategory['rules'] as List<dynamic>?) ?? const [],
      activeRules,
    );
  }
  // 2) Включённые категории — в жёстком порядке, кроме «ru».
  for (final key in kCategoryOrder) {
    if (key == 'base' || key == 'ru') continue;
    if (!p.ruleCategories.contains(key)) continue;
    final category = kRuleCategories[key];
    if (category == null) continue;
    addProviders((category['providers'] as List<dynamic>?) ?? const []);
    addRules(
      (category['rules'] as List<dynamic>?) ?? const [],
      activeRules,
    );
  }
  // 3) Пресеты сервисов — ОБЯЗАТЕЛЬНО до категории «ru»: их правила
  //    (пуши Apple/FCM из пресета «Ghostline») иначе перехватываются
  //    RULE-SET,apple,DIRECT и становятся мёртвыми.
  for (final name in p.servicePresets) {
    final preset = kServiceRules[name];
    if (preset == null) continue;
    addProviders((preset['providers'] as List<dynamic>?) ?? const []);
    addRules((preset['rules'] as List<dynamic>?) ?? const [], activeRules);
  }
  // 4) Категория «ru» — RU-сервисы и RU-домены напрямую.
  if (p.ruleCategories.contains('ru')) {
    final ruCategory = kRuleCategories['ru'];
    if (ruCategory != null) {
      addProviders((ruCategory['providers'] as List<dynamic>?) ?? const []);
      addRules(
        (ruCategory['rules'] as List<dynamic>?) ?? const [],
        activeRules,
      );
    }
  }
  // 5) Обход блокировок RU.
  if (p.ruUnblock) {
    addProviders((kRuUnblock['providers'] as List<dynamic>?) ?? const []);
    addRules((kRuUnblock['rules'] as List<dynamic>?) ?? const [], activeRules);
  }
  // 6) CDN-пресеты: несут своих провайдеров и правила.
  for (final name in p.cdnPresets) {
    final preset = kCdnRules[name];
    if (preset == null) continue;
    addProviders((preset['providers'] as List<dynamic>?) ?? const []);
    addRules((preset['rules'] as List<dynamic>?) ?? const [], activeRules);
  }
  var allRules = activeRules;

  for (final rule in p.customRules) {
    final type = rule['type'] ?? '';
    final value = rule['value'] ?? '';
    final action = rule['action'] ?? '';
    if (value.isEmpty || action.isEmpty) continue;
    if (type == 'RULE-SET') {
      if (!ruleProviders.containsKey(value)) continue;
      allRules.add('RULE-SET,$value,$action');
      continue;
    }
    const known = [
      'PROCESS-NAME',
      'DOMAIN-SUFFIX',
      'DOMAIN',
      'IP-CIDR',
      'GEOIP',
      'GEOSITE',
      'DOMAIN-KEYWORD',
    ];
    if (known.contains(type)) {
      final line = '$type,$value,$action';
      if (!allRules.contains(line)) allRules.add(line);
    }
  }

  final seen = <String>{};
  final uniqueRules = <String>[];
  for (final rule in allRules) {
    if (!seen.contains(rule)) {
      seen.add(rule);
      uniqueRules.add(rule);
    }
  }
  final matchIndex = uniqueRules.indexWhere((r) => r.startsWith('MATCH,'));
  if (matchIndex != -1) {
    final match = uniqueRules.removeAt(matchIndex);
    uniqueRules.add(match);
  } else {
    uniqueRules.add('MATCH,PROXY');
  }

  // --- сборка ---
  final routeExcludes = [
    '0.0.0.0/8',
    '10.0.0.0/8',
    '100.64.0.0/10',
    '127.0.0.0/8',
    '169.254.0.0/16',
    '172.16.0.0/12',
    '192.0.0.0/24',
    '192.0.2.0/24',
    '192.88.99.0/24',
    '192.168.0.0/16',
    '198.18.0.0/15',
    '198.51.100.0/24',
    '203.0.113.0/24',
    '224.0.0.0/3',
    '::/127',
    'fc00::/7',
    'fe80::/10',
    'ff00::/8',
  ];

  // Выбор стека TUN: mips/gvisor/system/mixed — совпадает с дропдауном
  // генератора. mips пишется в YAML как есть; при применении профиля
  // getRealTun (clash_config.dart) отдаст ядру gvisor — в текущем ядре
  // mipstack в основном TUN не заведён, литеральный mips был бы отклонён
  // («invalid tun stack»). Всё прочее — fallback на gvisor.
  const validStacks = {'mips', 'gvisor', 'system', 'mixed'};
  final tunStack = (p.tunStack != null &&
          validStacks.contains(p.tunStack!.toLowerCase()))
      ? p.tunStack!.toLowerCase()
      : 'gvisor';

  final tun = <String, dynamic>{
    'enable': true,
    'stack': tunStack,
    'auto-route': true,
    'auto-detect-interface': true,
    'strict-route': true,
    'dns-hijack': ['any:53', 'tcp://any:53'],
    'route-exclude-address': routeExcludes,
  };
  final mtu = int.tryParse(p.mtu ?? '');
  if (mtu != null && mtu > 0) tun['mtu'] = mtu;

  final config = <String, dynamic>{
    ...kStaticObj.map((k, v) => MapEntry(k, jsonDecode(jsonEncode(v)))),
    'dns': dnsObj,
    'proxy-groups': groups,
    'rule-providers': ruleProviders,
    'rules': uniqueRules,
    'tun': tun,
    'sniffer': {
      'enable': true,
      'force-dns-mapping': true,
      'override-destination': false,
      'parse-pure-ip': true,
      'skip-dst-address': routeExcludes,
      'sniff': {
        'HTTP': {
          'override-destination': true,
          'ports': [80, '8080-8880'],
        },
        'TLS': {
          // Подмена назначения для TLS нужна, чтобы rule-сопоставление
          // работало по реальному SNI даже на голых IP (критично для
          // respect-rules в DNS и для списков-доменов).
          'override-destination': true,
          'ports': [443, 8443],
        },
      },
    },
  };

  if (p.providerMode) {
    if (p.providerUrl.trim().isEmpty) {
      throw Exception('Введите URL подписки в формате YAML.');
    }
    // providerUa — probe-решение сборки (см. generator_view): если панель
    // под подменным UA отдаёт урезанный список, провайдеру вписан свой
    // header с полным UA. Свой header уважается state.dart (patchRawConfig):
    // подмена туда НЕ вписывается, ядро качает подписку полным UA.
    final providerUa = p.providerUa.trim();
    config['proxy-providers'] = {
      'subscription': {
        'type': 'http',
        'url': p.providerUrl.trim(),
        'interval': p.providerInterval,
        'path': './provider/proxies.yaml',
        // Синхронизация удаления мёртвых нод (dead_nodes): выжившие
        // исключения основного провайдера переживают пересборку.
        if (p.providerExclude.trim().isNotEmpty)
          'exclude-filter': p.providerExclude.trim(),
        // Панели часто отдают share-ссылки с self-signed сертификатами,
        // а конвертер ядра мапит insecure → skip-cert-verify не для всех
        // протоколов (например, для tuic не мапит вовсе). Явный override
        // выравнивает поведение с статическим режимом.
        'override': {'skip-cert-verify': true},
        'health-check': {'enable': true, 'url': urlTest, 'interval': 600},
        if (providerUa.isNotEmpty)
          'header': {
            'User-Agent': [providerUa],
          },
        // Заголовки подмены клиента (UA/X-Hwid/device) сюда при пустом
        // providerUa не пишутся: они применяются на уровне приложения
        // ко всем http-провайдерам при каждом применении профиля
        // (state.dart, patchRawConfig).
      },
    };
  } else {
    if (proxyList.isEmpty) {
      throw Exception('Нет прокси: вставьте ссылки или импортируйте конфиг.');
    }
    config['proxies'] = proxyList;
  }

  // Подписки резерва сосуществуют с основным провайдером режима
  // provider: ключи разные ('subscription' vs sub1..subN).
  if (reserveProviders.isNotEmpty) {
    final existing = config['proxy-providers'];
    if (existing is Map<String, dynamic>) {
      existing.addAll(reserveProviders);
    } else {
      config['proxy-providers'] = reserveProviders;
    }
  }

  return yamlDump(config);
}

// ---------------- YAML-эмиттер ----------------

bool _needsQuoting(String s) {
  if (s.isEmpty) return true;
  if (RegExp(r'^[\s]|[\s]$').hasMatch(s)) return true;
  if (RegExp(
    r'^[-?:,\[\]{}#&*!|>"'
    '%@`]',
  ).hasMatch(s)) {
    return true;
  }
  if (s.contains(': ') || s.contains(' #')) return true;
  if (s.contains('\n') || s.contains('\t')) return true;
  if (RegExp(r'^[0-9+\-.]+$').hasMatch(s) && double.tryParse(s) != null) {
    return true;
  }
  const specials = ['true', 'false', 'null', '~', 'yes', 'no', 'on', 'off'];
  if (specials.contains(s.toLowerCase())) return true;
  return false;
}

String _yamlScalar(String s) {
  if (!_needsQuoting(s)) return s;
  return '"${s.replaceAll('\\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n').replaceAll('\t', r'\t')}"';
}

void _yamlWrite(StringBuffer buf, Object? value, int indent) {
  final pad = ' ' * indent;
  if (value is Map<String, dynamic>) {
    if (value.isEmpty) {
      buf.write('{}\n');
      return;
    }
    value.forEach((key, v) {
      final k = _yamlScalar(key);
      if (v is Map<String, dynamic> && v.isNotEmpty) {
        buf.write('$pad$k:\n');
        _yamlWrite(buf, v, indent + 2);
      } else if (v is List<dynamic> && v.isNotEmpty) {
        buf.write('$pad$k:\n');
        _yamlWrite(buf, v, indent + 2);
      } else {
        buf.write('$pad$k: ');
        _yamlWrite(buf, v, indent + 2);
      }
    });
  } else if (value is List<dynamic>) {
    if (value.isEmpty) {
      buf.write('[]\n');
      return;
    }
    for (final item in value) {
      if (item is Map<String, dynamic>) {
        if (item.isEmpty) {
          buf.write('$pad- {}\n');
          continue;
        }
        var first = true;
        item.forEach((key, v) {
          final k = _yamlScalar(key);
          if (first) {
            buf.write('$pad- ');
            first = false;
          } else {
            buf.write('$pad  ');
          }
          if (v is Map<String, dynamic> && v.isNotEmpty) {
            buf.write('$k:\n');
            _yamlWrite(buf, v, indent + 4);
          } else if (v is List<dynamic> && v.isNotEmpty) {
            buf.write('$k:\n');
            _yamlWrite(buf, v, indent + 4);
          } else {
            buf.write('$k: ');
            _yamlWrite(buf, v, indent + 4);
          }
        });
      } else if (item is List<dynamic>) {
        buf.write('$pad- ');
        _yamlWrite(buf, item, indent + 2);
      } else {
        buf.write('$pad- ');
        _yamlWrite(buf, item, indent + 2);
      }
    }
  } else if (value is String) {
    buf.write(_yamlScalar(value));
    buf.write('\n');
  } else if (value is bool || value is int || value == null) {
    buf.write('${value ?? 'null'}\n');
  } else if (value is double) {
    buf.write('${value % 1 == 0 ? value.toInt() : value}\n');
  } else {
    buf.write(_yamlScalar('$value'));
    buf.write('\n');
  }
}

/// Детерминированный block-style YAML, совместимый с mihomo.
String yamlDump(Map<String, dynamic> config) {
  final buf = StringBuffer();
  _yamlWrite(buf, config, 0);
  return buf.toString();
}
