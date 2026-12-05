// ignore_for_file: invalid_annotation_target
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bett_box/clash/core.dart';
import 'package:bett_box/common/common.dart';
import 'package:bett_box/enum/enum.dart';
import 'package:bett_box/generator/generator_core.dart';
import 'package:bett_box/state.dart';
import 'package:dio/dio.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:yaml/yaml.dart';

import 'clash_config.dart';
import 'spoof_report.dart';
import 'sub_spoof.dart';

part 'generated/profile.freezed.dart';
part 'generated/profile.g.dart';

typedef SelectedMap = Map<String, String>;

@freezed
abstract class SubscriptionInfo with _$SubscriptionInfo {
  const factory SubscriptionInfo({
    @Default(0) int upload,
    @Default(0) int download,
    @Default(0) int total,
    @Default(0) int expire,
  }) = _SubscriptionInfo;

  factory SubscriptionInfo.fromJson(Map<String, Object?> json) =>
      _$SubscriptionInfoFromJson(json);

  static int? _parseValue(String? value) {
    if (value == null) return null;
    return int.tryParse(value) ?? double.tryParse(value)?.toInt();
  }

  factory SubscriptionInfo.formHString(String? info) {
    if (info == null) return const SubscriptionInfo();
    final list = info.split(';');
    Map<String, int?> map = {};
    for (final i in list) {
      final keyValue = i.trim().split('=');
      if (keyValue.length < 2) continue;
      map[keyValue[0]] = _parseValue(keyValue[1]);
    }
    return SubscriptionInfo(
      upload: map['upload'] ?? 0,
      download: map['download'] ?? 0,
      total: map['total'] ?? 0,
      expire: map['expire'] ?? 0,
    );
  }
}

extension SubscriptionInfoExtension on SubscriptionInfo {
  String? get expireDesc {
    if (expire > 0) {
      final expireDate =
          DateTime.fromMillisecondsSinceEpoch(expire * 1000).show;
      final isExpired =
          expire * 1000 < DateTime.now().millisecondsSinceEpoch;
      return isExpired
          ? '${appLocalizations.expired} · $expireDate'
          : expireDate;
    }
    return total > 0 ? appLocalizations.infiniteTime : null;
  }
}

@freezed
abstract class Profile with _$Profile {
  const factory Profile({
    required String id,
    String? label,
    String? currentGroupName,
    @Default('') String url,
    DateTime? lastUpdateDate,
    required Duration autoUpdateDuration,
    SubscriptionInfo? subscriptionInfo,
    @Default(true) bool autoUpdate,
    @Default({}) SelectedMap selectedMap,
    @Default({}) Set<String> unfoldSet,
    @Default(OverrideData()) OverrideData overrideData,
    @JsonKey(includeToJson: false, includeFromJson: false)
    @Default(false)
    bool isUpdating,
    @Default(true) bool useScriptOverride,
    String? ageSecretKey,
    @JsonKey(name: 'group-switches') @Default({}) Map<String, bool> groupSwitches,
  }) = _Profile;

  factory Profile.fromJson(Map<String, Object?> json) =>
      _$ProfileFromJson(json);

  factory Profile.normal({String? label, String url = '', String? ageSecretKey}) {
    return Profile(
      label: label,
      url: url,
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      autoUpdateDuration: defaultUpdateDuration,
      ageSecretKey: ageSecretKey,
    );
  }
}

@freezed
abstract class OverrideData with _$OverrideData {
  const factory OverrideData({
    @Default(false) bool enable,
    @Default(OverrideRule()) OverrideRule rule,
  }) = _OverrideData;

  factory OverrideData.fromJson(Map<String, Object?> json) =>
      _$OverrideDataFromJson(json);
}

extension OverrideDataExt on OverrideData {
  List<String> get runningRule {
    if (!enable) {
      return [];
    }
    return rule.rules.map((item) => item.value).toList();
  }
}

@freezed
abstract class OverrideRule with _$OverrideRule {
  const factory OverrideRule({
    @Default(OverrideRuleType.override) OverrideRuleType type,
    @Default([]) List<Rule> overrideRules,
    @Default([]) List<Rule> addedRules,
  }) = _OverrideRule;

  factory OverrideRule.fromJson(Map<String, Object?> json) =>
      _$OverrideRuleFromJson(json);
}

extension OverrideRuleExt on OverrideRule {
  List<Rule> get rules => switch (type == OverrideRuleType.override) {
    true => overrideRules,
    false => addedRules,
  };

  OverrideRule updateRules(List<Rule> Function(List<Rule> rules) builder) {
    if (type == OverrideRuleType.added) {
      return copyWith(addedRules: builder(addedRules));
    }
    return copyWith(overrideRules: builder(overrideRules));
  }
}

extension ProfilesExt on List<Profile> {
  Profile? getProfile(String? profileId) {
    final index = indexWhere((profile) => profile.id == profileId);
    return index == -1 ? null : this[index];
  }
}

extension ProfileExtension on Profile {
  ProfileType get type =>
      url.isEmpty == true ? ProfileType.file : ProfileType.url;

  bool get realAutoUpdate => url.isEmpty == true ? false : autoUpdate;

  Future<void> checkAndUpdate() async {
    final isExists = await check();
    if (!isExists) {
      if (url.isNotEmpty) {
        await update();
      }
    }
  }

  Future<bool> check() async {
    final profilePath = await appPath.getProfilePath(id);
    return await File(profilePath).exists();
  }

  Future<File> getFile() async {
    final path = await appPath.getProfilePath(id);
    final file = File(path);
    final isExists = await file.exists();
    if (!isExists) {
      await file.create(recursive: true);
    }
    return file;
  }

  Future<int> get profileLastModified async {
    final file = await getFile();
    return (await file.lastModified()).microsecondsSinceEpoch;
  }

  Future<Profile> update({bool validate = true}) async {
    // Подмена клиента подписки (User-Agent/X-Hwid + device-заголовки) —
    // индивидуальная настройка профиля, иначе глобальная клиентская
    // (Настройки → Общие → «Подмена клиента подписок»).
    final subSpoof = await resolveEffectiveSubSpoof(id);
    final spoofHeaders = await subSpoof.resolveHeaders();
    await SpoofReport.write(
      'ПРОФИЛЬ $id | GET $url | подмена: '
      '${subSpoof.isEnabled ? subSpoof.client : 'выкл'}',
    );
    if (spoofHeaders != null && spoofHeaders.isNotEmpty) {
      // Журнал подмены: в debug-логе приложения видно, какой клиент
      // реально представляется при скачивании этой подписки.
      commonPrint.log(
        'SubSpoof[$id]: скачиваю подписку как «${subSpoof.client}», '
        'User-Agent: ${spoofHeaders['User-Agent']}, '
        'X-Hwid: ${spoofHeaders.containsKey('X-Hwid') ? 'да' : 'нет'}',
      );
      final hwid = spoofHeaders['X-Hwid'];
      await SpoofReport.write(
        '  UA: ${spoofHeaders['User-Agent']} | X-Hwid: '
        '${hwid == null ? 'НЕТ' : hwid} | прочие: '
        '${spoofHeaders.entries.where((e) => e.key != 'User-Agent' && e.key != 'X-Hwid').map((e) => '${e.key}: ${e.value}').join('; ')}',
      );
    } else {
      await SpoofReport.write('  заголовки подмены не применены');
    }
    Response response;
    try {
      response = await request.getFileResponseForUrl(
        url,
        extraHeaders: spoofHeaders,
      );
    } catch (e) {
      await SpoofReport.write('  ОШИБКА запроса: $e');
      rethrow;
    }
    await _reportSubResponse(
      id,
      response,
      onlyStatusAndHeaders: false,
    );
    // HWID-панели (3x-ui и форки) отвечают отказом HTTP 404 с маркерами
    // X-Hwid-Not-Supported / X-Hwid-Max-Devices-Reached; без проверки
    // пользователь увидит криптическую ошибку валидатора вместо причины.
    final hwidUnsupported =
        response.headers['x-hwid-not-supported']?.firstOrNull;
    if (hwidUnsupported != null) {
      throw Exception(
        'панель не поддерживает HWID-подмену для этой подписки '
        '(X-Hwid-Not-Supported) — отключите подмену X-Hwid или смените '
        'пресет клиента',
      );
    }
    final hwidMaxDevices =
        response.headers['x-hwid-max-devices-reached']?.firstOrNull;
    if (hwidMaxDevices != null) {
      throw Exception(
        'у панели исчерпан лимит устройств для этой подписки '
        '(X-Hwid-Max-Devices-Reached). Сбросьте устройства в боте/панели '
        'или впишите в подмене тот же X-Hwid, что у уже работающего '
        'клиента (например neko+)',
      );
    }
    final statusCode = response.statusCode ?? 0;
    if (statusCode >= 400) {
      throw Exception(
        'панель ответила отказом HTTP $statusCode. При включённой '
        'подмене это обычно значит: пресет клиента не принят '
        '(попробуйте другой), X-Hwid отклонён (впишите значение '
        'работающего клиента) либо ссылка недействительна',
      );
    }
    final disposition = response.headers['content-disposition']?.firstOrNull;
    final userinfo = response.headers['subscription-userinfo']?.firstOrNull;
    // Probe-объединение узлов: панели режут список по User-Agent, причём
    // не только «v2ray против clash» — подменные пресеты (Happ/v2RayTun/
    // Incy) получают урезанный список ссылок, clash.meta и
    // FlClash/ClashMetaForAndroid — РАЗНЫЕ наборы (на тестовой панели
    // первый содержит Mieru, второй — VLESS PQ/CDN). Докачиваем подписку
    // под остальными «полными» UA (kGeneratorProbeUas) и объединяем:
    // профиль видит ВСЕ узлы — и с подменой, и без неё. Ошибки probe
    // глушатся: минимум — основной ответ, поведение не меняется.
    Uint8List bodyBytes = _bytesFromResponseData(response.data);
    try {
      final merged = await _mergeSubscriptionProbes(
        url,
        bodyBytes,
        primaryUa: (spoofHeaders?['User-Agent'] ?? globalState.ua).trim(),
      );
      if (merged != null) {
        bodyBytes = merged;
      }
    } on Object {
      // Probe-объединение не должно ломать обновление подписки.
    }
    return await copyWith(
      label: label ?? utils.getFileNameForDisposition(disposition) ?? id,
      subscriptionInfo: SubscriptionInfo.formHString(userinfo),
    ).saveFile(bodyBytes, validate: validate);
  }

  Future<Profile> saveFile(Uint8List bytes, {bool validate = true}) async {
    String content = utf8.decode(bytes);
    final key = ageSecretKey;
    if (key != null && key.isNotEmpty) {
      try {
        final decrypted = await clashCore.decryptAgeConfig(content, key);
        if (decrypted.isNotEmpty) {
          content = decrypted;
        }
      } catch (_) {}
    }
    content = await _convertSubBodyIfNeeded(this, content);
    content = utils.patchYamlConfig(content);
    // stack: mips ядро в основном TUN не принимает — роняет и валидацию
    // (validateConfig → config.Parse), и разбор файла при активации
    // (getConfig → UnmarshalRawConfig). Нормализуем ДО записи: в файле
    // профиля будет gvisor, поведение то же (см. normalizeMipsStackConfig).
    content = utils.normalizeMipsStackConfig(content);
    if (validate) {
      final message =
          await clashCore.validateConfig(content, ageSecretKey: ageSecretKey);
      if (message.isNotEmpty) {
        final patched = utils.patchValidateConfig(content);
        if (patched != content) {
          final patchedMessage =
              await clashCore.validateConfig(patched, ageSecretKey: ageSecretKey);
          if (patchedMessage.isEmpty) {
            content = patched;
          } else {
            throw message;
          }
        } else {
          throw message;
        }
      }
    }
    final file = await getFile();
    await file.writeAsString(content);
    return copyWith(lastUpdateDate: DateTime.now());
  }

  Future<Profile> saveFileWithString(String value) async {
    String content = value;
    final key = ageSecretKey;
    if (key != null && key.isNotEmpty) {
      try {
        final decrypted = await clashCore.decryptAgeConfig(content, key);
        if (decrypted.isNotEmpty) {
          content = decrypted;
        }
      } catch (_) {}
    }
    content = await _convertSubBodyIfNeeded(this, content);
    content = utils.patchYamlConfig(content);
    // Аналогично saveFile: mips → gvisor до валидации и записи файла,
    // иначе ядро отвечает «invalid tun stack» прямо в генераторе.
    content = utils.normalizeMipsStackConfig(content);
    final message =
        await clashCore.validateConfig(content, ageSecretKey: ageSecretKey);
    if (message.isNotEmpty) {
      final patched = utils.patchValidateConfig(content);
      if (patched != content) {
        final patchedMessage =
            await clashCore.validateConfig(patched, ageSecretKey: ageSecretKey);
        if (patchedMessage.isEmpty) {
          content = patched;
        } else {
          throw message;
        }
      } else {
        throw message;
      }
    }
    final file = await getFile();
    await file.writeAsString(content);
    return copyWith(lastUpdateDate: DateTime.now());
  }
}

// ---------------- Тело подписки в формате реального клиента ----------------
//
// Панели, проверяющие клиента (UA/X-Hwid), отвечают «подменным»
// запросам телом в формате реального приложения: построчные
// share-ссылки (vless://, ss://, trojan://, …), часто с #-шапкой
// (profile-title, subscription-userinfo), либо base64-блобом. Раньше
// такое тело сохранялось «как есть», и валидация ядра падала («это не
// YAML-конфиг») — профиль не создавался и «ноды не загружались», хотя
// в v2ray-клиентах (NekoBox+, Happ, …) та же подписка работала.
// Теперь тело распознаётся и оборачивается в минимальный mihomo-конфиг
// с proxy-provider на исходный URL: ядро само скачает и разберёт
// список ссылок (тот же конвертер, что обрабатывает провайдер
// генератора), а подмена профиля (UA/X-Hwid/device-заголовки) из
// SubSpoofStore переносится в заголовки провайдера.

final RegExp _subSchemeLineRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*://');
final RegExp _subHtmlRe = RegExp(
  r'^\s*(<!DOCTYPE|<html)',
  caseSensitive: false,
);

/// Похоже ли тело на готовый mihomo-конфиг (YAML или JSON).
bool _isMihomoConfigBody(String body) {
  final trimmed = body.trimLeft();
  if (trimmed.startsWith('{')) {
    // JSON-конфиг: ядро принимает JSON, не трогаем.
    return true;
  }
  return RegExp(
    r'^\s*(proxies|proxy-providers|proxy-groups|rule-providers)\s*:',
    multiLine: true,
  ).hasMatch(body);
}

/// Первая содержательная строка-ссылка (схема://…), либо null.
/// #-строки (шапка v2raytun/Happ-подписок) и пустые пропускаются.
String? _firstShareLinkLine(String body) {
  for (final raw in body.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (_subSchemeLineRe.hasMatch(line)) return line;
    return null;
  }
  return null;
}

/// Записывает в отчёт подмены ответ панели: статус, тип тела, размер,
/// маркеры отказа x-hwid-* и начало тела. По этому блоку в
/// экспортированном логе видно, приняла панель подмену и ЧТО отдала
/// (подписка/HTML-страница/отказ), — без этого разбор «не работает»
/// вслепую: основной журнал держит только последние 256 записей,
/// и потоки лога ядра вытесняют строки [APP] из выгрузки.
Future<void> _reportSubResponse(
  String id,
  Response response, {
  required bool onlyStatusAndHeaders,
}) async {
  try {
    final status = response.statusCode ?? 0;
    final contentType = response.headers['content-type']?.join(', ') ?? '-';
    final markers = <String>[];
    for (final name in [
      'x-hwid-not-supported',
      'x-hwid-max-devices-reached',
      'x-hwid-limit',
      'subscription-userinfo',
      'profile-title',
      'content-disposition',
    ]) {
      final value = response.headers[name]?.join(', ');
      if (value != null && value.isNotEmpty) {
        markers.add('$name: $value');
      }
    }
    await SpoofReport.write(
      '  ОТВЕТ: HTTP $status | content-type: $contentType'
      '${markers.isEmpty ? '' : ' | ${markers.join(' | ')}'}',
    );
    if (onlyStatusAndHeaders) {
      return;
    }
    final data = response.data;
    Uint8List bytes;
    if (data is Uint8List) {
      bytes = data;
    } else if (data is List<int>) {
      bytes = Uint8List.fromList(data);
    } else if (data is String) {
      bytes = Uint8List.fromList(utf8.encode(data));
    } else {
      await SpoofReport.write('  ТЕЛО: непонятный тип ${data.runtimeType}');
      return;
    }
    final preview = utf8
        .decode(
          bytes.length > 120 ? bytes.sublist(0, 120) : bytes,
          allowMalformed: true,
        )
        .replaceAll('\n', ' ')
        .replaceAll('\r', '');
    await SpoofReport.write(
      '  ТЕЛО: ${bytes.length} байт | начало: "$preview"',
    );
  } catch (_) {}
}

/// base64-блоб (v2ray-подписка), внутри которого share-ссылки.
bool _base64BodyHasShareLinks(String body) {
  final compact = body.replaceAll(RegExp(r'\s'), '');
  if (compact.length < 16) return false;
  if (!RegExp(r'^[A-Za-z0-9+/=\-_]+$').hasMatch(compact)) return false;
  try {
    final normalized = compact.replaceAll('-', '+').replaceAll('_', '/');
    final padding = (4 - normalized.length % 4) % 4;
    final decoded = utf8.decode(
      base64.decode(normalized + '=' * padding),
      allowMalformed: true,
    );
    return _firstShareLinkLine(decoded) != null;
  } catch (_) {
    return false;
  }
}

/// YAML-строка в двойных кавычках с экранированием спецсимволов.
/// Значения динамические (URL, UA, hwid, модель) — кавычим всегда.
String _subYamlQuote(String value) {
  final escaped = value
      .replaceAll('\\', '\\\\')
      .replaceAll('"', '\\"')
      .replaceAll('\n', '\\n')
      .replaceAll('\t', '\\t')
      .replaceAll('\r', '\\r');
  return '"$escaped"';
}

/// Распознаёт тело-«не конфиг» (share-ссылки / base64) и оборачивает
/// в конфиг с proxy-provider. YAML/JSON-конфиги и всё нераспознанное
/// проходят без изменений (их валидирует ядро как раньше). Осмысленно
/// распознанный отказ панели (HTML вместо подписки) даёт понятную
/// ошибку вместо криптики валидатора.
Future<String> _convertSubBodyIfNeeded(Profile profile, String content) async {
  final url = profile.url.trim();
  // Обёртка осмысленна только для URL-профилей: телу нужна ссылка
  // для proxy-provider. Файловые профили и вставки не трогаем.
  if (url.isEmpty ||
      (!url.startsWith('http://') && !url.startsWith('https://'))) {
    return content;
  }
  final trimmed = content.trim();
  if (trimmed.isEmpty) {
    return content;
  }
  if (_subHtmlRe.hasMatch(trimmed)) {
    throw Exception(
      'сервер вернул HTML-страницу вместо подписки — панель отклонила '
      'запрос (проверьте срок действия ссылки и подмену клиента)',
    );
  }
  // Отказ панели текстом (без HTTP-ошибки на уровне запроса): «Not found»
  // у HWID-панелей 3x-ui означает «устройство не найдено/лимит слотов»,
  // русское сообщение — «ключ перевыпущен/подписка кончилась».
  final lowered = trimmed.toLowerCase();
  if (trimmed.length <= 256 &&
      (lowered == 'not found' ||
          lowered.startsWith('ссылка на подписку') ||
          lowered.startsWith('the subscription link'))) {
    throw Exception(
      'панель отказала в выдаче подписки: ответ «$trimmed». Если панель '
      'привязывает устройства по X-Hwid — впишите в подмене тот же '
      'X-Hwid, что у работающего клиента (например neko+), или сбросьте '
      'устройства в боте/панели (см. README пакета)',
    );
  }
  if (_isMihomoConfigBody(trimmed)) {
    return content;
  }
  // JSON/YAML-СПИСОК (ноды объектами либо массив ссылок): панели
  // отдают такой формат «чужим» клиентам — ядро его не разбирает
  // («cannot unmarshal !!seq into provider.ProxySchema»), профиль не
  // проходил валидацию и не создавался. Оборачиваем в провайдер так
  // же, как share-ссылки: тело качает приложение (SubPreload) и
  // нормализует в proxies: до старта ядра. v2ray-json — массив
  // полных Xray-конфигов (панели happ/v2raytun/INCY), его
  // нормализатор тоже раскрывает в proxies:.
  try {
    final normalized = normalizeSubProviderBody(trimmed);
    if (normalized != null &&
        (normalized.format == 'share-links' ||
            normalized.format == 'yaml-node-list' ||
            normalized.format == 'client-config' ||
            normalized.format == 'v2ray-json')) {
      return _buildSubProviderWrapper(profile);
    }
  } catch (_) {}
  final isLinkList = _firstShareLinkLine(trimmed) != null;
  if (!isLinkList && !_base64BodyHasShareLinks(trimmed)) {
    return content;
  }
  return _buildSubProviderWrapper(profile);
}

/// Минимальный рабочий конфиг: provider с исходным URL + заголовки
/// подмены профиля + одна select-группа + MATCH-правило. Секции
/// tun/dns ядро и приложение дополняют при запуске, как и для любого
/// другого профиля.
Future<String> _buildSubProviderWrapper(Profile profile) async {
  Map<String, String>? headers;
  try {
    final spoof = await resolveEffectiveSubSpoof(profile.id);
    headers = await spoof.resolveHeaders();
  } catch (_) {}
  final b = StringBuffer()
    ..writeln('# bettboxr-sub-wrap: тело подписки (share-ссылки/base64/')
    ..writeln('# v2ray-JSON) обёрнуто в proxy-provider — ядро скачивает и')
    ..writeln('# разбирает его само; заголовки подмены профиля сохранены.')
    ..writeln('mode: rule')
    ..writeln('log-level: silent')
    ..writeln('ipv6: true')
    ..writeln('proxy-providers:')
    ..writeln('  subscription:')
    ..writeln('    type: http')
    ..writeln('    url: ${_subYamlQuote(profile.url.trim())}')
    ..writeln('    interval: 86400')
    ..writeln('    path: ./provider/bettboxr_sub_${profile.id}.yaml')
    ..writeln('    override:')
    ..writeln('      skip-cert-verify: true')
    ..writeln('    health-check:')
    ..writeln('      enable: true')
    ..writeln('      url: https://www.gstatic.com/generate_204')
    ..writeln('      interval: 600');
  if (headers != null && headers.isNotEmpty) {
    b.writeln('    header:');
    headers.forEach((name, value) {
      b.writeln('      $name: [${_subYamlQuote(value)}]');
    });
  }
  b
    ..writeln('proxy-groups:')
    ..writeln('  - name: PROXY')
    ..writeln('    type: select')
    ..writeln('    use: [subscription]')
    ..writeln('rules:')
    ..writeln('  - MATCH,PROXY');
  return b.toString();
}

// ---------------- Объединение ответов панели под разными UA ----------------
//
// Панели отдают РАЗНЫЕ списки узлов разным клиентам: подменным
// пресетам (Happ/v2RayTun/Incy) — урезанный plain-список ссылок,
// clash.meta — свой набор, FlClash/ClashMetaForAndroid — свой (на
// тестовой панели первый содержит Mieru, второй — VLESS PQ/CDN, и
// только объединение даёт все узлы). После основного запроса подписка
// докачивается под каждым probe-UA из kGeneratorProbeUas, отличным от
// основного, все ответы разбираются в ноды (parseSubscriptionBody) и
// объединяются (unionProxyLists, дедуп по тип|сервер|порт|имя). Порядок
// и состав основного ответа сохраняются; probe-UA получает приоритет
// только для узлов, которых в основном ответе не было.

Uint8List _bytesFromResponseData(dynamic data) {
  if (data is Uint8List) return data;
  if (data is List<int>) return Uint8List.fromList(data);
  if (data is String) return Uint8List.fromList(utf8.encode(data));
  return Uint8List(0);
}

/// Разбирает тело ответа панели в список нод. null — тело не
/// распознано (HTML-отказ панели, пустой или нераспознаваемый ответ).
List<Map<String, dynamic>>? _parseSubResponseNodes(Uint8List bytes) {
  if (bytes.isEmpty) return null;
  try {
    final text = utf8.decode(bytes, allowMalformed: true);
    final parsed = parseSubscriptionBody(text);
    return parsed.isEmpty ? null : parsed;
  } on Object {
    return null;
  }
}

/// Скачивает подписку под остальными «полными» UA и объединяет с
/// основным ответом. Возвращает новое тело, если объединение добавило
/// узлы; null — добавлять нечего (панель не режет список) либо все
/// probe недоступны.
Future<Uint8List?> _mergeSubscriptionProbes(
  String url,
  Uint8List primaryBytes, {
  required String primaryUa,
}) async {
  final primaryNodes = _parseSubResponseNodes(primaryBytes);
  if (primaryNodes == null) return null;
  final primaryText = utf8.decode(primaryBytes, allowMalformed: true);
  // Полный клиентский конфиг (YAML с proxies: и proxy-groups:) — ноды
  // дописываются в него (группы/правила панели сохраняются). Иначе
  // (ссылки/base64/v2ray-JSON) — статический конфиг из объединения
  // вместо обёртки proxy-provider: ядро в обёртке докачало бы список
  // ОДНИМ UA и снова получило урезанный набор.
  final isFullConfig =
      _isMihomoConfigBody(primaryText.trim()) &&
      RegExp(r'^\s*proxy-groups\s*:', multiLine: true).hasMatch(primaryText);
  var merged = List.of(primaryNodes);
  var changed = false;
  for (final probeUa in kGeneratorProbeUas) {
    if (sameGeneratorUa(probeUa, primaryUa)) continue;
    try {
      final res = await request.getFileResponseForUrl(
        url,
        extraHeaders: {'User-Agent': probeUa},
      );
      final status = res.statusCode ?? 0;
      if (status < 200 || status >= 400) continue;
      final probeNodes = _parseSubResponseNodes(
        _bytesFromResponseData(res.data),
      );
      if (probeNodes == null || probeNodes.isEmpty) continue;
      final before = merged.length;
      merged = unionProxyLists(merged, probeNodes);
      await SpoofReport.write(
        'ПОДПИСКА | probe $probeUa: ${probeNodes.length} узлов, '
        'объединение ${merged.length}',
      );
      if (merged.length != before) changed = true;
    } on Object {
      // probe недоступен (отказ панели, таймаут) — не мешает основному.
    }
  }
  if (!changed) return null;
  // Панель может выдать под разными UA узлы с одинаковыми ярлыками и
  // разными адресами: имена обязаны быть уникальными для mihomo —
  // дубликаты получают суффикс («-1», «-2»…), primary-имена сохраняются.
  ensureUniqueNames(merged);
  final extra = merged.sublist(primaryNodes.length);
  await SpoofReport.write(
    'ПОДПИСКА | объединение UA: основной список ${primaryNodes.length} '
    'узлов, итого ${merged.length} (+${extra.length})',
  );
  if (extra.isEmpty) return null;
  if (isFullConfig) {
    final patched = _mergeNodesIntoClashYaml(primaryText, extra);
    if (patched != null) {
      return Uint8List.fromList(utf8.encode(patched));
    }
    // Структура YAML не распознана — ответ панели не трогаем.
    return null;
  }
  return Uint8List.fromList(utf8.encode(_buildMergedNodesConfig(merged)));
}

/// Статический конфиг из объединённых нод: proxies + select/url-test
/// группы (как у панельных подписок) + MATCH-правило. Используется,
/// когда основной ответ — не mihomo-конфиг (список ссылок/base64/
/// v2ray-JSON): замена обёртки proxy-provider на полный объединённый
/// список.
String _buildMergedNodesConfig(List<Map<String, dynamic>> nodes) {
  final names = <String>[];
  for (final node in nodes) {
    final name = '${node['name'] ?? ''}'.trim();
    if (name.isNotEmpty) names.add(name);
  }
  final b = StringBuffer()
    ..writeln('# bettboxr-sub-merged: подписка собрана приложением из')
    ..writeln('# ответов панели под разными User-Agent — все узлы сразу.')
    ..writeln('mode: rule')
    ..writeln('log-level: silent')
    ..writeln('ipv6: true')
    ..writeln('proxies:');
  for (final node in nodes) {
    b.writeln('  - ${jsonEncode(node)}');
  }
  b
    ..writeln('proxy-groups:')
    ..writeln('  - name: PROXY')
    ..writeln('    type: select')
    ..writeln('    proxies:')
    ..writeln('      - Авто');
  for (final name in names) {
    b.writeln('      - ${_subYamlQuote(name)}');
  }
  b.writeln('  - name: Авто');
  b.writeln('    type: url-test');
  b.writeln('    proxies:');
  for (final name in names) {
    b.writeln('      - ${_subYamlQuote(name)}');
  }
  b
    ..writeln('    interval: 300')
    ..writeln('    tolerance: 50')
    ..writeln('    url: https://www.gstatic.com/generate_204')
    ..writeln('rules:')
    ..writeln('  - MATCH,PROXY');
  return b.toString();
}

/// Дописывает недостающие ноды в полный clash-YAML панели: в секцию
/// proxies: и в списки proxies: тех групп, которые уже перечисляют
/// ноды (группы с use: провайдером и группы, ссылающиеся только на
/// другие группы, не трогаются). null — структура YAML не похожа на
/// ожидаемую (секции не найдены, имена не извлечены, результат не
/// читается как YAML): ответ панели тогда остаётся как есть.
String? _mergeNodesIntoClashYaml(
  String yaml,
  List<Map<String, dynamic>> extra,
) {
  if (extra.isEmpty) return null;
  final lines = LineSplitter.split(yaml);
  final proxiesIdx = lines.indexWhere(
    (l) => RegExp(r'^proxies\s*:\s*$').hasMatch(l),
  );
  final groupsIdx = lines.indexWhere(
    (l) => RegExp(r'^proxy-groups\s*:\s*$').hasMatch(l),
  );
  if (proxiesIdx == -1 || groupsIdx == -1 || groupsIdx <= proxiesIdx) {
    return null;
  }
  final itemRe = RegExp(r'^(\s*)-\s+name\s*:\s*(.*)$');
  String scalar(String raw) {
    final t = raw.trim();
    if (t.length >= 2 &&
        ((t.startsWith('"') && t.endsWith('"')) ||
            (t.startsWith("'") && t.endsWith("'")))) {
      return t.substring(1, t.length - 1);
    }
    // Встроенный комментарий отбрасываем («имя # комментарий»).
    return t.split(' #').first.trim();
  }

  // Имена существующих нод и групп (элементы списков на 2-м уровне).
  final existingNodeNames = <String>{};
  for (var i = proxiesIdx + 1; i < groupsIdx; i++) {
    final m = itemRe.firstMatch(lines[i]);
    if (m == null || m.group(1)!.length != 2) continue;
    existingNodeNames.add(scalar(m.group(2)!));
  }
  final groupNames = <String>{};
  for (var i = groupsIdx + 1; i < lines.length; i++) {
    final m = itemRe.firstMatch(lines[i]);
    if (m == null || m.group(1)!.length != 2) continue;
    groupNames.add(scalar(m.group(2)!));
  }
  if (existingNodeNames.isEmpty || groupNames.isEmpty) return null;
  final nodesToAdd = <Map<String, dynamic>>[];
  for (final node in extra) {
    final name = '${node['name'] ?? ''}'.trim();
    if (name.isEmpty || groupNames.contains(name)) continue;
    nodesToAdd.add(node);
  }
  if (nodesToAdd.isEmpty) return null;
  // Правки (индекс вставки -> строки), применяются с конца, чтобы
  // индексы более ранних вставок оставались корректными.
  final edits = <MapEntry<int, List<String>>>[];
  edits.add(MapEntry(groupsIdx, [
    for (final node in nodesToAdd) '  - ${jsonEncode(node)}',
  ]));
  // Группы: блок = от «  - name: …» до следующего «  - name: …»/конца.
  var i = groupsIdx + 1;
  while (i < lines.length) {
    final startLine = lines[i];
    final startMatch = itemRe.firstMatch(startLine);
    if (startMatch == null || startMatch.group(1)!.length != 2) {
      i++;
      continue;
    }
    var end = i + 1;
    while (end < lines.length) {
      final m = itemRe.firstMatch(lines[end]);
      if (m != null && m.group(1)!.length == 2) break;
      end++;
    }
    final blockLines = lines.sublist(i, end);
    final usesProvider = blockLines.any(
      (l) => RegExp(r'^\s+use\s*:').hasMatch(l),
    );
    final listIdx = blockLines.indexWhere(
      (l) => RegExp(r'^\s+proxies\s*:\s*$').hasMatch(l),
    );
    if (!usesProvider && listIdx != -1) {
      // Элементы списка группы — до следующего ключа (не «- …»).
      var lastItem = -1;
      var itemPrefix = '';
      final listed = <String>{};
      for (var j = listIdx + 1; j < blockLines.length; j++) {
        final m = RegExp(r'^(\s*)-\s+(.*)$').firstMatch(blockLines[j]);
        if (m == null) break;
        lastItem = j;
        itemPrefix = '${m.group(1)!}- ';
        listed.add(scalar(m.group(2)!));
      }
      // Группа перечисляет именно ноды — дописать недостающие имена.
      final isNodeGroup = listed.any(existingNodeNames.contains);
      if (isNodeGroup && lastItem >= 0 && itemPrefix.isNotEmpty) {
        final additions = <String>[];
        for (final node in nodesToAdd) {
          final name = '${node['name'] ?? ''}'.trim();
          if (listed.contains(name)) continue;
          additions.add('$itemPrefix${_subYamlQuote(name)}');
        }
        if (additions.isNotEmpty) {
          edits.add(MapEntry(i + lastItem + 1, additions));
        }
      }
    }
    i = end;
  }
  edits.sort((a, b) => b.key.compareTo(a.key));
  final out = List<String>.of(lines);
  for (final edit in edits) {
    out.insertAll(edit.key, edit.value);
  }
  final patched = out.join('\n');
  try {
    // Контрольная проверка: результат обязан читаться как YAML, иначе
    // ответ панели остаётся без изменений.
    final doc = loadYaml(patched);
    if (doc is! YamlMap || doc['proxies'] is! YamlList) {
      return null;
    }
  } on Object {
    return null;
  }
  return patched;
}
