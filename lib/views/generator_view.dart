// Экран «Генератор BettboxR» — нативный порт веб-генератора «РКН ОФФЛАЙН».
// Вставка ссылок/подписок/AWG-конфигов → правила и пресеты → создание профиля.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bett_box/common/common.dart';
import 'package:bett_box/enum/enum.dart';
import 'package:bett_box/generator/generator_core.dart';
import 'package:bett_box/models/models.dart';
import 'package:bett_box/providers/providers.dart';
import 'package:bett_box/state.dart';
import 'package:bett_box/widgets/widgets.dart';
import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------- Пресеты DNS (порт «Шаг 1: DNS» веб-генератора) ----------------
// Значения пресетов 1:1 из https://github.com/cube5472/RKN-gen-mihomo
// (index.html, select.dns-preset). Отличие: Яндекс-варианты вынесены первыми
// и помечены как РФ-доступные — зарубежные DoH/DoT (AdGuard, Google,
// Cloudflare) в РФ регулярно режутся на 853/443 порту.

const String _kDnsPresetDefault = 'default';
const String _kDnsPresetCustom = 'custom';

const String _kFieldDefaultNs = 'defaultNameserver';
const String _kFieldNameserver = 'nameserver';
const String _kFieldProxyNs = 'proxyServerNameserver';

// Ключ SharedPreferences: шаблоны настроек генератора («Мой вариант 1» и т.п.).
const String _kPrefsTemplatesKey = 'bb.generator.templates.v1';

// Плейсхолдер выпадающего списка шаблонов.
const String _kNoTemplateLabel = '— Выберите шаблон —';

class _DnsPreset {
  final String key;
  final String label;
  final String value;
  const _DnsPreset(this.key, this.label, this.value);
}

const List<_DnsPreset> _kDnsPresets = [
  _DnsPreset(
    'rf-dot',
    '🇷🇺 Яндекс (DoT) — работает в РФ',
    'tls://77.88.8.8#skip-cert-verify=true, tls://77.88.8.1#skip-cert-verify=true',
  ),
  _DnsPreset('rf-plain', '🇷🇺 Яндекс (обычные) — работает в РФ', '77.88.8.8, 77.88.8.1'),
  _DnsPreset(
    'doh-cf',
    '🔒 Cloudflare (DoH)',
    'https://cloudflare-dns.com/dns-query#skip-cert-verify=true',
  ),
  _DnsPreset('doh-google', '🔒 Google (DoH)', 'https://dns.google/dns-query#skip-cert-verify=true'),
  _DnsPreset(
    'doh-adguard',
    '🔒 AdGuard (DoH)',
    'https://dns.adguard.com/dns-query#skip-cert-verify=true',
  ),
  _DnsPreset('doh-quad9', '🔒 Quad9 (DoH)', 'https://dns.quad9.net/dns-query#skip-cert-verify=true'),
  _DnsPreset(
    'doh-opendns',
    '🔒 OpenDNS (DoH)',
    'https://doh.opendns.com/dns-query#skip-cert-verify=true',
  ),
  _DnsPreset(
    'dot-cf',
    '🔒 Cloudflare (DoT)',
    'tls://1.1.1.1#skip-cert-verify=true, tls://1.0.0.1#skip-cert-verify=true',
  ),
  _DnsPreset(
    'dot-google',
    '🔒 Google (DoT)',
    'tls://8.8.8.8#skip-cert-verify=true, tls://8.8.4.4#skip-cert-verify=true',
  ),
  _DnsPreset(
    'dot-adguard',
    '🔒 AdGuard (DoT)',
    'tls://94.140.14.14#skip-cert-verify=true, tls://94.140.15.15#skip-cert-verify=true',
  ),
  _DnsPreset(
    'dot-quad9',
    '🔒 Quad9 (DoT)',
    'tls://9.9.9.9#skip-cert-verify=true, tls://149.112.112.112#skip-cert-verify=true',
  ),
  _DnsPreset(
    'dot-opendns',
    '🔒 OpenDNS (DoT)',
    'tls://208.67.222.222#skip-cert-verify=true, tls://208.67.220.220#skip-cert-verify=true',
  ),
  _DnsPreset('plain-cf', '🌐 Cloudflare (обычные)', '1.1.1.1, 1.0.0.1'),
  _DnsPreset('plain-google', '🌐 Google (обычные)', '8.8.8.8, 8.8.4.4'),
  _DnsPreset('plain-adguard', '🌐 AdGuard (обычные)', '94.140.14.14, 94.140.15.15'),
  _DnsPreset('plain-quad9', '🌐 Quad9 (обычные)', '9.9.9.9, 149.112.112.112'),
  _DnsPreset('plain-opendns', '🌐 OpenDNS (обычные)', '208.67.222.222, 208.67.220.220'),
];

class GeneratorView extends ConsumerStatefulWidget {
  // Режим пересборки: профиль-цель и его текущий YAML (с маркером).
  // Заданы → генератор открывается с параметрами профиля (пресеты,
  // DNS, правила, ноды), кнопка внизу пересобирает этот же профиль
  // вместо создания нового.
  final Profile? rebuildProfile;
  final String? rebuildYaml;

  const GeneratorView({super.key, this.rebuildProfile, this.rebuildYaml});

  @override
  ConsumerState<GeneratorView> createState() => _GeneratorViewState();
}

class _GeneratorViewState extends ConsumerState<GeneratorView> {
  final _linksController = TextEditingController();
  final _customRulesController = TextEditingController();
  final _providerUrlController = TextEditingController();
  final _urlTestController = TextEditingController(
    text: 'https://www.gstatic.com/generate_204',
  );
  final _mtuController = TextEditingController();
  /// Выбор TUN-стека в генераторе (mips/gvisor/system/mixed; mips при
  /// применении конфига отдаётся ядру как gvisor — см. getRealTun).
  String _tunStack = 'gvisor';
  // DNS (раздел «7. DNS»): пустое поле = дефолт веб-генератора
  // (kDefaultDnsValues в buildConfig).
  final _defaultNsController = TextEditingController();
  final _nameserverController = TextEditingController();
  final _proxyNsController = TextEditingController();
  final Map<String, String> _dnsSelection = {
    _kFieldDefaultNs: _kDnsPresetDefault,
    _kFieldNameserver: _kDnsPresetDefault,
    _kFieldProxyNs: _kDnsPresetDefault,
  };

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 20),
    ),
  );

  // Категории правил (универсальный дедуплицированный набор; «base»
  // всегда включена и чекбокса не имеет — см. kSelectableCategories).
  final Map<String, bool> _ruleCategories = {
    for (final key in kSelectableCategories) key: true,
  };

  // Пресеты сервисов и CDN
  late Map<String, bool> _servicePresets;
  late Map<String, bool> _cdnPresets;
  bool _ruUnblock = true;
  bool _providerMode = false;
  // Синхронизация удаления мёртвых нод (dead_nodes): exclude-filter
  // основного провайдера в режиме provider. В форме не отображается;
  // заполняется из маркера при пересборке, сбрасывается шаблонами.
  String _providerExclude = '';
  final _providerIntervalController = TextEditingController(text: '86400');

  // --- Резерв (fallback), раздел 8 ---
  bool _reserveEnabled = false;
  // Подписки резерва: url + интервал обновления. Порядок в списке =
  // приоритет fallback (первая строка перебирается раньше).
  final List<Map<String, TextEditingController>> _reserveSubs = [];
  // Основная нода (приоритет 1): имя из _proxies; '' — не использовать.
  String _reservePrimary = '';
  final _reserveHealthController = TextEditingController(text: '300');

  List<Map<String, dynamic>> _proxies = [];
  // Кэш разобранных подписок (URL -> прокси): правки локального текста и
  // неудачные обновления не должны «стирать» уже скачанные ноды.
  final Map<String, List<Map<String, dynamic>>> _fetchedProxies = {};

  // Probe-решения union (URL -> лучший UA): панель под текущим UA
  // отдала МЕНЬШЕ нод, чем под каким-то из probe-UA
  // (kGeneratorProbeUas), — при сборке конфига провайдеру/подписке
  // резерва вписывается свой header с этим UA (state.dart уважает свой
  // header провайдера и подмену туда не вписывает). Нет URL в карте —
  // подмена применяется как раньше; поведение без probe не меняется.
  final Map<String, String> _fullListUaByUrl = {};
  final List<List<String>> _chains = [];
  bool _parsing = false;
  List<String> _problems = const [];
  List<String> _pendingUrls = const [];
  String _lastParsedText = '';

  // Шаблоны настроек генератора (галочки/DNS/правила, без ссылок и прокси).
  final List<Map<String, dynamic>> _templates = [];
  String? _selectedTemplateName;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _servicePresets = {for (final key in kServiceRules.keys) key: false};
    _servicePresets['telegram'] = true;
    _servicePresets['discord'] = true;
    _servicePresets['youtube'] = true;
    // AI-сервисы по умолчанию: без этого правила `ai -> 🤖 AI` не попадают
    // в конфиг, и трафик ChatGPT/Claude/Gemini идёт через общий PROXY.
    _servicePresets['ai'] = true;
    _cdnPresets = {for (final key in kCdnRules.keys) key: false};
    _linksController.addListener(_onLinksChanged);
    _loadTemplates();
    if (_isRebuild) _hydrateForRebuild();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _linksController.removeListener(_onLinksChanged);
    _linksController.dispose();
    _customRulesController.dispose();
    _providerUrlController.dispose();
    _urlTestController.dispose();
    _mtuController.dispose();
    _defaultNsController.dispose();
    _nameserverController.dispose();
    _proxyNsController.dispose();
    _providerIntervalController.dispose();
    _reserveHealthController.dispose();
    for (final sub in _reserveSubs) {
      sub['url']?.dispose();
      sub['interval']?.dispose();
      sub['exclude']?.dispose();
    }
    _dio.close();
    super.dispose();
  }

  bool get _isRebuild =>
      widget.rebuildProfile != null && widget.rebuildYaml != null;

  // ---------------- Режим пересборки: загрузка параметров профиля ----------------

  // Заполняет форму параметрами из маркера профиля. Пресеты/DNS/правила
  // проходят через _applyTemplateData (тот же путь, что и у шаблонов);
  // ноды восстанавливаются из params.proxies, а в поле «Источники»
  // подставляется YAML-блок proxies: из самого конфига — тогда правка
  // текста и повторное нажатие «Разобрать» не теряют ноды.
  void _hydrateForRebuild() {
    final yaml = widget.rebuildYaml;
    if (yaml == null || yaml.isEmpty) return;
    final params = extractGeneratorParams(yaml);
    if (params == null) return;
    final proxiesBlock = params.providerMode
        ? ''
        : extractProxiesYamlBlock(yaml);
    _applyTemplateData(<String, dynamic>{
      'urlTest': params.urlTest,
      'defaultNameserver': params.defaultNameserver,
      'nameserver': params.nameserver,
      'proxyServerNameserver': params.proxyServerNameserver,
      'mtu': params.mtu,
      'providerMode': params.providerMode,
      'providerUrl': params.providerUrl,
      'providerInterval': params.providerInterval,
      'reserveEnabled': params.reserveEnabled,
      'reserveSubscriptions': params.reserveSubscriptions,
      'reservePrimaryNode': params.proxies.any(
            (proxy) => '${proxy['name']}' == params.reservePrimaryNode,
          )
          ? params.reservePrimaryNode
          : '',
      'reserveHealthInterval': params.reserveHealthInterval,
      'ruUnblock': params.ruUnblock,
      'ruleCategories': List<String>.from(params.ruleCategories),
      'servicePresets': List<String>.from(params.servicePresets),
      'cdnPresets': List<String>.from(params.cdnPresets),
      'customRules': params.customRules
          .map((r) => '${r['type']},${r['value']},${r['action']}')
          .join('\n'),
    });
    // После _applyTemplateData: она сбрасывает исключения удаления
    // (шаблон = сборка с нуля), пересборка же восстанавливает их из
    // маркера. Работает и для providerMode — до её early-return.
    _providerExclude = params.providerExclude;
    // UA-решения probe-сверки из маркера: пересборка не гоняет probe
    // повторно, конфиг собирается с теми же заголовками провайдеров.
    if (params.providerUa.isNotEmpty) {
      _fullListUaByUrl[params.providerUrl.trim()] = params.providerUa;
    } else {
      _fullListUaByUrl.remove(params.providerUrl.trim());
    }
    for (final entry in params.reserveUas.entries) {
      if (entry.value.isNotEmpty) {
        _fullListUaByUrl[entry.key.trim()] = entry.value;
      } else {
        _fullListUaByUrl.remove(entry.key.trim());
      }
    }
    if (params.providerMode) return;
    // _lastParsedText обновляем ДО смены текста: слушатель
    // _onLinksChanged сработает синхронно и не запланирует разбор.
    _lastParsedText = proxiesBlock;
    setState(() {
      _proxies = List<Map<String, dynamic>>.from(params.proxies);
      _chains
        ..clear()
        ..addAll(params.chains.map((c) => List<String>.from(c)));
      if (proxiesBlock.isNotEmpty) {
        _linksController.text = proxiesBlock;
      }
    });
  }

  // ---------------- Разбор источников ----------------

  void _onLinksChanged() {
    if (_linksController.text == _lastParsedText) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 900), () {
      if (mounted && _linksController.text != _lastParsedText) {
        _parseSources(fetchUrls: false);
      }
    });
  }

  String _hostOf(String url) {
    try {
      return Uri.parse(url).host;
    } on Object {
      return url;
    }
  }

  // Краткая подпись чекбокса категории: сколько HTTP-списков качается
  // и их имена (inline-провайдеры не скачиваются и не считаются).
  String _categoryProvidersSummary(String key) {
    final category = kRuleCategories[key];
    final providers = category == null
        ? const <String>[]
        : (category['providers'] as List<dynamic>? ?? const [])
              .cast<String>()
              .where((name) => kRuleProviders[name] is Map)
              .where(
                (name) => kRuleProviders[name]['type'] != 'inline',
              )
              .toList();
    if (providers.isEmpty) return 'списков не скачивает';
    return '${providers.length} ${_pluralLists(providers.length)}: '
        '${providers.join(', ')}';
  }

  String _pluralLists(int n) {
    if (n % 10 == 1 && n % 100 != 11) return 'список';
    if ([2, 3, 4].contains(n % 10) && ![12, 13, 14].contains(n % 100)) {
      return 'списка';
    }
    return 'списков';
  }

  Future<String> _fetchText(
    String url, {
    String? uaOverride,
    bool withSpoof = true,
  }) async {
    // Подмена клиента — настройка ПРИЛОЖЕНИЯ (Настройки → Общие →
    // «Подмена клиента подписок»), генератор для неё отдельного UI не
    // имеет. Включённая глобальная подмена действует и на скачивание
    // подписок здесь; выключенная — обычный clash-запрос.
    // uaOverride — принудительный UA probe-сверки (kGeneratorFullListUa):
    // запрос идёт ровно как обычный clash-клиент, без device-заголовков
    // и X-Hwid подмены (withSpoof: false).
    var headers = <String, String>{'User-Agent': 'clash.meta/1.19.0'};
    if (uaOverride != null && uaOverride.isNotEmpty) {
      headers = {'User-Agent': uaOverride};
    } else if (withSpoof) {
      try {
        final globalSpoof = await SubSpoofStore.getGlobal();
        final spoofHeaders = await globalSpoof.resolveHeaders();
        if (spoofHeaders != null) {
          headers = spoofHeaders;
        }
      } catch (_) {}
    }
    await SpoofReport.write(
      'ГЕНЕРАТОР | GET $url | UA: ${headers['User-Agent']} | '
      'X-Hwid: ${headers['X-Hwid'] ?? 'НЕТ'}',
    );
    Response<String> response;
    try {
      response = await _dio.get<String>(
        url,
        options: Options(
          responseType: ResponseType.plain,
          followRedirects: true,
          validateStatus: (code) => code != null && code >= 200 && code < 400,
          headers: headers,
        ),
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        rethrow;
      }
      // Резервный путь: прямой защищённый фетч мимо туннеля
      // (VpnService.protect) — как в request.dart. Обычный путь может
      // упасть на сети/DNS ядра; подписка должна скачиваться всегда.
      final native = await protectedFetchNative(url, headers);
      if (native == null || native['error'] != null) {
        await SpoofReport.write(
          '  ОШИБКА запроса: $e (резерв: '
          '${native?['error'] ?? 'недоступен'})',
        );
        rethrow;
      }
      final status = (native['status'] as num?)?.toInt() ?? 0;
      if (status < 200 || status >= 400) {
        await SpoofReport.write(
          '  ОТВЕТ: HTTP $status (резерв) | отказ',
        );
        rethrow;
      }
      final body = utf8.decode(
        base64Decode('${native['body'] ?? ''}'),
        allowMalformed: true,
      );
      response = Response<String>(
        requestOptions: RequestOptions(path: url),
        data: body,
        statusCode: status,
      );
    }
    final body = response.data ?? '';
    if (body.trim().isEmpty) {
      await SpoofReport.write('  ОТВЕТ: HTTP ${response.statusCode ?? 0} | пустое тело');
      throw Exception('сервер вернул пустой ответ');
    }
    await SpoofReport.write(
      '  ОТВЕТ: HTTP ${response.statusCode ?? 0} | ОК: '
      '${body.length} байт | начало: "${body.trim().substring(0, body.trim().length > 100 ? 100 : body.trim().length).replaceAll('\n', ' ')}"',
    );
    return body;
  }

  /// Текущий «основной» UA скачивания подписок: подменный (если включена
  /// глобальная подмена) либо штатный clash.meta генератора.
  Future<String> _primarySubUa() async {
    try {
      final globalSpoof = await SubSpoofStore.getGlobal();
      final spoofHeaders = await globalSpoof.resolveHeaders();
      final ua = spoofHeaders?['User-Agent']?.trim() ?? '';
      if (ua.isNotEmpty) return ua;
    } on Object {}
    return kGeneratorFullListUa;
  }

  /// Список probe-UA для объединения: все «полные» UA из
  /// [kGeneratorProbeUas], отличные от основного. Probe выполняется
  /// ВСЕГДА (не только при подмене): панель режет список и между
  /// clash-клиентами — без подмены основной UA clash.meta получает
  /// ноды Mieru, но не получает VLESS PQ/CDN, которые отдаются
  /// FlClash/ClashMetaForAndroid. Ошибки probe не блокируют разбор.
  Future<List<String>> _fullListProbeUas() async {
    final primary = await _primarySubUa();
    return kGeneratorProbeUas
        .where((ua) => !sameGeneratorUa(ua, primary))
        .toList();
  }

  /// Probe-решения для provider-режима (раздел 9) и подписок резерва
  /// (раздел 8): их URL не проходят через «Разобрать» (раздел 1), поэтому
  /// перед сборкой конфига каждый URL сверяется со всеми «полными» UA
  /// (см. [kGeneratorProbeUas]). Провайдер/резерв скачивают одним UA,
  /// поэтому из probe-набора выбирается UA с САМЫМ БОЛЬШИМ списком —
  /// он вписывается им своим header'ом (state.dart уважает свой header
  /// провайдера). Уже решённые URL не скачиваются повторно. Ошибки не
  /// блокируют сборку — без решения провайдер работает как раньше
  /// (подмена инжектируется при применении профиля).
  Future<void> _ensureFullListDecisions() async {
    final urls = <String>{};
    if (_providerMode) {
      final u = _providerUrlController.text.trim();
      if (u.startsWith('http://') || u.startsWith('https://')) urls.add(u);
    }
    if (_reserveEnabled) {
      for (final sub in _reserveSubs) {
        final u = (sub['url']?.text ?? '').trim();
        if (u.startsWith('http://') || u.startsWith('https://')) urls.add(u);
      }
    }
    for (final url in urls) {
      if (_fullListUaByUrl.containsKey(url)) continue;
      try {
        final body = await _fetchText(url);
        final parsed = parseSubscriptionBody(body);
        var bestUa = '';
        var bestCount = parsed.length;
        for (final probeUa in await _fullListProbeUas()) {
          try {
            final probeBody = await _fetchText(
              url,
              uaOverride: probeUa,
              withSpoof: false,
            );
            final probeParsed = parseSubscriptionBody(probeBody);
            if (probeParsed.length > bestCount) {
              bestCount = probeParsed.length;
              bestUa = probeUa;
            }
          } on Object {
            await SpoofReport.write(
              'ГЕНЕРАТОР | probe $probeUa ${_hostOf(url)}: недоступен',
            );
          }
        }
        if (bestUa.isNotEmpty) {
          _fullListUaByUrl[url] = bestUa;
          await SpoofReport.write(
            'ГЕНЕРАТОР | probe ${_hostOf(url)}: под текущим UA '
            '${parsed.length} узлов, лучший probe-UA $bestUa даёт '
            '$bestCount → провайдер/резерв получают его',
          );
        } else {
          _fullListUaByUrl.remove(url);
        }
      } on Object {
        _fullListUaByUrl.remove(url);
      }
    }
  }

  Future<void> _parseSources({bool fetchUrls = true}) async {
    if (_parsing) return;
    // ВАЖНО: строки локального текста сохраняются КАК ЕСТЬ (с отступами) —
    // отступы критичны для YAML. Отделяем только чистые URL-строки.
    final rawLines = _linksController.text.split(RegExp(r'\r?\n'));
    final urls = <String>[];
    final localLines = <String>[];
    for (final line in rawLines) {
      final t = line.trim();
      if (t.isEmpty) continue;
      if (t.startsWith('http://') || t.startsWith('https://')) {
        // http(s)://user:pass@host:port — это ссылка на HTTP/SOCKS5-прокси
        // (userinfo в URL), а не подписка.
        if (RegExp(r'^https?://[^/@]+@').hasMatch(t)) {
          localLines.add(line);
        } else {
          urls.add(t);
        }
      } else {
        localLines.add(line);
      }
    }
    _lastParsedText = _linksController.text;
    // Подписки, удалённые из текста, вычищаем из кэша; одинаковые URL
    // не скачиваем дважды.
    _fetchedProxies.removeWhere((url, _) => !urls.contains(url));
    final uniqueUrls = urls.toSet().toList();
    setState(() {
      _parsing = true;
      _problems = const [];
      // Жёлтая подсказка — только про ещё не скачанные подписки.
      _pendingUrls = fetchUrls
          ? const []
          : uniqueUrls.where((u) => !_fetchedProxies.containsKey(u)).toList();
    });
    final collected = <Map<String, dynamic>>[];
    final problems = <String>[];
    try {
      if (localLines.isNotEmpty) {
        final localText = localLines.join('\n');
        // Clash-YAML (в т.ч. вставленные конфиги и импорт файлов):
        // распознаём по ключу proxies: и вынимаем список прокси.
        if (RegExp(r'^\s*proxies\s*:', multiLine: true).hasMatch(localText)) {
          try {
            collected.addAll(parseYamlSubscription(localText));
          } on Object catch (e) {
            // Убираем технический префикс "Exception: ", оставляем суть.
            final msg = e.toString().replaceFirst(
              RegExp(r'^Exception:\s*'),
              '',
            );
            problems.add('YAML: $msg');
          }
        }
        // Ссылки и WG/AWG-INI (строки YAML не ссылки — молча пропустятся).
        try {
          collected.addAll(parseManualInput(localText));
        } on Object catch (e) {
          problems.add('Ошибка разбора: $e');
        }
        if (collected.isEmpty && problems.isEmpty) {
          final sample = localLines.first;
          problems.add(
            'Локальные строки не распознаны. Поддержка: ссылки vless:// '
            'ss:// ssr:// trojan:// hy2:// tuic:// anytls:// vmess:// '
            'hysteria:// warp:// masque:// awg:// wg:// socks5:// '
            'http(s)://user:pass@host:port, конфиги WG/AWG '
            '([Interface]…[Peer]), clash-YAML с ключом proxies:. '
            'Пример строки: '
            '${sample.length > 40 ? '${sample.substring(0, 40)}…' : sample}',
          );
        }
      }
      if (fetchUrls) {
        for (final url in uniqueUrls) {
          try {
            final body = await _fetchText(url);
            final dropped = <String>[];
            var parsed = parseSubscriptionBody(body, droppedLog: dropped);
            // Probe-объединение со ВСЕМИ «полными» UA (clash.meta,
            // clash-семейство приложения, v2rayNG): панели режут подписку
            // по User-Agent не только v2ray-клиентам — clash.meta и
            // FlClash/ClashMetaForAndroid тоже получают РАЗНЫЕ списки.
            // Каждый probe отличен от основного UA; недостающие ноды
            // добавляются через unionProxyLists. Лучший probe-UA
            // запоминается: при сборке конфига провайдер/резерв получит
            // свой header с ним (state.dart уважает свой header).
            final primaryCount = parsed.length;
            var probeBestUa = '';
            var probeBestCount = 0;
            for (final probeUa in await _fullListProbeUas()) {
              try {
                final probeBody = await _fetchText(
                  url,
                  uaOverride: probeUa,
                  withSpoof: false,
                );
                final probeParsed = parseSubscriptionBody(probeBody);
                if (probeParsed.isEmpty) continue;
                if (probeParsed.length > probeBestCount) {
                  probeBestCount = probeParsed.length;
                  probeBestUa = probeUa;
                }
                final before = parsed.length;
                parsed = unionProxyLists(parsed, probeParsed);
                final added = parsed.length - before;
                await SpoofReport.write(
                  'ГЕНЕРАТОР | probe $probeUa для ${_hostOf(url)}: '
                  '${probeParsed.length} узлов, добавлено $added '
                  '(итого ${parsed.length})',
                );
                if (added > 0) {
                  problems.add(
                    'Подписка ${_hostOf(url)}: панель отдала $before узлов '
                    'под текущим UA и $added под $probeUa — добавлены '
                    'недостающие (итого ${parsed.length}).',
                  );
                }
              } on Object catch (e) {
                await SpoofReport.write(
                  'ГЕНЕРАТОР | probe $probeUa для '
                  '${_hostOf(url)} не удался: $e — пропущен',
                );
              }
            }
            if (probeBestUa.isNotEmpty && probeBestCount > primaryCount) {
              _fullListUaByUrl[url] = probeBestUa;
            } else {
              _fullListUaByUrl.remove(url);
            }
            if (dropped.isNotEmpty) {
              await SpoofReport.write(
                'ГЕНЕРАТОР | ${_hostOf(url)} | парсер отбросил '
                '${dropped.length} строк(и):\n  '
                '${dropped.join('\n  ')}',
              );
              problems.add(
                'Подписка ${_hostOf(url)}: парсер отбросил '
                '${dropped.length} строк(и) — причины в журнале подмены',
              );
            }
            if (parsed.isEmpty) {
              problems.add('Подписка ${_hostOf(url)}: прокси не найдены');
              continue;
            }
            _fetchedProxies[url] = parsed;
            collected.addAll(parsed);
          } on Object catch (e) {
            // Сеть или парсинг упали — отдаём ранее скачанные прокси,
            // чтобы неудачное обновление не «стирало» подписку.
            final cached = _fetchedProxies[url];
            if (cached != null && cached.isNotEmpty) {
              collected.addAll(cached);
              problems.add(
                'Подписка ${_hostOf(url)}: $e — показаны ранее '
                'загруженные прокси',
              );
            } else {
              // Последний шанс: полный UA. Панель могла отказать именно
              // подменному клиенту (HWID/device-заголовки) — тогда
              // обычный clash-запрос проходит, и подписка не теряется.
              try {
                final fullBody = await _fetchText(
                  url,
                  uaOverride: kGeneratorFullListUa,
                  withSpoof: false,
                );
                final fullParsed = parseSubscriptionBody(fullBody);
                if (fullParsed.isNotEmpty) {
                  _fetchedProxies[url] = fullParsed;
                  _fullListUaByUrl[url] = kGeneratorFullListUa;
                  collected.addAll(fullParsed);
                  problems.add(
                    'Подписка ${_hostOf(url)}: $e — скачано резервным '
                    'UA $kGeneratorFullListUa '
                    '(${fullParsed.length} узлов)',
                  );
                  continue;
                }
              } on Object {}
              problems.add('Подписка ${_hostOf(url)}: $e');
            }
          }
        }
      } else {
        // Правка текста без перезагрузки: подписки берём из кэша, чтобы
        // локальные добавления (конфиг AWG/WARP, ссылки) не затирали их.
        for (final url in uniqueUrls) {
          final cached = _fetchedProxies[url];
          if (cached != null) collected.addAll(cached);
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _parsing = false;
          _proxies = uniqueProxies(collected);
          _problems = problems;
        });
      }
    }
  }

  Future<void> _importFile() async {
    try {
      final files = await picker.pickerFiles(
        allowedExtensions: ['conf', 'yaml', 'yml', 'txt'],
      );
      if (files == null || files.isEmpty) return;
      final buffer = StringBuffer(_linksController.text);
      for (final file in files) {
        final Uint8List bytes;
        try {
          bytes = await file.readAsBytes();
        } on Object {
          continue;
        }
        if (bytes.isEmpty) continue;
        if (buffer.isNotEmpty) buffer.writeln();
        buffer.writeln(utf8.decode(bytes, allowMalformed: true));
      }
      setState(() {
        _linksController.text = buffer.toString();
      });
      await _parseSources();
    } on Object catch (e) {
      _showError('Ошибка импорта: $e');
    }
  }

  // ---------------- Удаление разобранных нод ----------------

  // Удаляем ноду из разобранных: имя вычищаем из цепочек (цепочка с менее
  // чем 2 узлами удаляется), чтобы не осталось битых ссылок dialer-proxy.
  void _deleteProxy(int index) {
    final name = '${_proxies[index]['name']}';
    setState(() {
      _proxies.removeAt(index);
      _chains.removeWhere((chain) {
        chain.remove(name);
        return chain.length < 2;
      });
    });
  }

  // ---------------- Цепочки ----------------

  Future<void> _addChain() async {
    if (_proxies.isEmpty) return;
    final selected = <String>[];
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return AlertDialog(
              title: const Text('Новая цепочка (dialer-proxy)'),
              content: SizedBox(
                width: double.maxFinite,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Отметьте прокси в порядке следования цепочки: '
                        'первый — вход, последний — выход.',
                        style: TextStyle(fontSize: 13),
                      ),
                    ),
                    for (final proxy in _proxies)
                      CheckboxListTile(
                        dense: true,
                        title: Text('${proxy['name']}'),
                        subtitle: Text(
                          '${proxy['type']} · ${proxy['server'] ?? ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        value: selected.contains(proxy['name']),
                        onChanged: (checked) {
                          setDialogState(() {
                            final name = proxy['name'] as String;
                            if (checked == true) {
                              selected.add(name);
                            } else {
                              selected.remove(name);
                            }
                          });
                        },
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Отмена'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('Добавить'),
                ),
              ],
            );
          },
        );
      },
    );
    if (result == true && selected.length >= 2 && mounted) {
      setState(() {
        _chains.add(selected);
      });
    } else if (result == true && mounted) {
      _showError('Для цепочки нужно минимум 2 прокси.');
    }
  }

  // ---------------- Создание профиля ----------------

  List<Map<String, String>> _parseCustomRules() {
    final rules = <Map<String, String>>[];
    for (var line in _customRulesController.text.split('\n')) {
      line = line.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(',');
      if (parts.length < 3) continue;
      rules.add({
        'type': parts[0].trim(),
        'value': parts[1].trim(),
        'action': parts.sublist(2).join(',').trim(),
      });
    }
    return rules;
  }

  Future<void> _createProfile() async {
    final error = _validateForm();
    if (error != null) {
      _showError(error);
      return;
    }
    final loading = ref.read(loadingProvider.notifier);
    loading.value = true;
    String yaml;
    try {
      // Probe-сверка подписок (разделы 8/9) с полным UA: панели, режущие
      // список под подменным UA, получают провайдера с собственным
      // header — ядро скачает все ноды (см. _ensureFullListDecisions).
      await _ensureFullListDecisions();
      yaml = _buildYamlConfig();
    } on Object catch (e) {
      if (!mounted) return;
      await globalState.showMessage(
        title: 'Генератор BettboxR',
        message: TextSpan(text: '$e'),
        cancelable: false,
      );
      return;
    } finally {
      loading.value = false;
    }
    if (!mounted) return;
    // Перед созданием профиля предлагаем задать имя: подставлен
    // автогенерированный вариант «BettboxR-ДД.ММ ЧЧ:ММ», его можно
    // сразу заменить. Отмена — профиль не создаётся.
    final label = await globalState.showCommonDialog<String>(
      dismissible: false,
      child: _ProfileNameDialog(suggestedName: _suggestedProfileLabel()),
    );
    if (label == null || label.trim().isEmpty || !mounted) return;
    loading.value = true;
    try {
      final profile = await Profile.normal(
        label: label,
      ).saveFileWithString(yaml);
      await globalState.appController.addProfile(profile);
      if (!mounted) return;
      await globalState.showMessage(
        title: 'Генератор BettboxR',
        message: TextSpan(
          text:
              'Профиль «$label» создан и добавлен. '
              'Проверьте список профилей — конфиг прошёл валидацию ядра.',
        ),
        cancelable: false,
      );
    } on Object catch (e) {
      if (!mounted) return;
      await globalState.showMessage(
        title: 'Генератор BettboxR',
        message: TextSpan(text: '$e'),
        cancelable: false,
      );
    } finally {
      loading.value = false;
    }
  }

  // Пересборка существующего профиля (кнопка в режиме _isRebuild):
  // конфиг собирается из ТЕКУЩЕГО состояния формы (пользователь мог
  // поменять пресеты), валидируется ядром и записывается в тот же
  // профиль. ID не меняется — выбранная нода и настройки профиля
  // сохраняются; активный профиль применяется на лету. Прежняя версия
  // файла остаётся рядом в «.bak» до следующей пересборки.
  Future<void> _rebuildProfile() async {
    final profile = widget.rebuildProfile!;
    final error = _validateForm();
    if (error != null) {
      _showError(error);
      return;
    }
    final confirmed = await globalState.showMessage(
      title: 'Пересобрать конфиг?',
      message: TextSpan(
        text: 'Профиль «${profile.label ?? profile.id}» будет заново '
            'собран из параметров на этой странице. Ручные правки '
            'файла будут потеряны; текущая версия сохранится в '
            'резервную копию рядом с конфигом.',
      ),
    );
    if (confirmed != true || !mounted) return;
    final loading = ref.read(loadingProvider.notifier);
    final appController = globalState.appController;
    loading.value = true;
    appController.setProfile(profile.copyWith(isUpdating: true));
    try {
      // Probe-сверка подписок (разделы 8/9) с полным UA — как в
      // _createProfile: решения сохраняются в params и переживают
      // «Пересобрать» через маркер.
      await _ensureFullListDecisions();
      final yaml = _buildYamlConfig();
      final oldFile = await profile.getFile();
      final oldContent = await oldFile.readAsString();
      final backupPath =
          '${await appPath.getProfilePath(profile.id)}.bak';
      await File(backupPath).writeAsString(oldContent, flush: true);
      final updated = await profile.saveFileWithString(yaml);
      appController.setProfileAndAutoApply(
        updated.copyWith(isUpdating: false),
      );
      if (!mounted) return;
      final backupName = backupPath.split('/').last;
      context.showNotifier('Конфиг пересобран (бэкап: $backupName)');
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } on Object catch (e) {
      appController.setProfile(profile.copyWith(isUpdating: false));
      if (!mounted) return;
      await globalState.showMessage(
        title: 'Генератор BettboxR',
        message: TextSpan(text: '$e'),
        cancelable: false,
      );
    } finally {
      loading.value = false;
    }
  }

  String _suggestedProfileLabel() {
    final now = DateTime.now();
    return 'BettboxR-${now.day.toString().padLeft(2, '0')}.'
        '${now.month.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';
  }

  // ---------------- Резерв (fallback): подписки ----------------

  List<String> get _staticProxyNames =>
      _proxies.map((proxy) => '${proxy['name']}').toList();

  void _addReserveSub() {
    setState(() {
      _reserveSubs.add({
        'url': TextEditingController(),
        'interval': TextEditingController(text: '86400'),
        'exclude': TextEditingController(),
      });
    });
  }

  void _removeReserveSub(int index) {
    final removed = _reserveSubs.removeAt(index);
    setState(() {});
    // Контроллеры утилизируем после того, как кадр без этих полей
    // будет собран: dispose контроллера живого TextField запрещён.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      removed['url']?.dispose();
      removed['interval']?.dispose();
      removed['exclude']?.dispose();
    });
  }

  // ---------------- Форма: валидация и сборка ----------------

  String? _validateForm() {
    if (_providerMode && _providerUrlController.text.trim().isEmpty) {
      return 'Укажите URL подписки в разделе 9 (режим provider).';
    }
    if (!_providerMode && _proxies.isEmpty) {
      return 'Нет прокси: вставьте ссылки или URL подписки в раздел 1 '
          'и нажмите «Разобрать».';
    }
    if (_reserveEnabled) {
      final hasSub = _reserveSubs.any(
        (sub) => (sub['url']?.text ?? '').trim().isNotEmpty,
      );
      if (!hasSub) {
        return 'Резерв включён (раздел 8), но не указан URL ни одной '
            'подписки.';
      }
      for (final sub in _reserveSubs) {
        final url = (sub['url']?.text ?? '').trim();
        if (url.isNotEmpty &&
            !url.startsWith('http://') &&
            !url.startsWith('https://')) {
          return 'Резерв (раздел 8): URL подписки должен начинаться '
              'с http:// или https://.';
        }
        // Мягкая проверка regex для exclude-filter: синтаксис Dart и Go
        // (regexp2) почти совпадает; невалидное ядро отвергло бы целиком.
        final exclude = (sub['exclude']?.text ?? '').trim();
        if (exclude.isNotEmpty) {
          try {
            RegExp(exclude);
          } on FormatException catch (_) {
            return 'Резерв (раздел 8): некорректный regex в поле '
                '«Исключить» подписки.';
          } on ArgumentError catch (_) {
            return 'Резерв (раздел 8): некорректный regex в поле '
                '«Исключить» подписки.';
          }
        }
      }
    }
    return null;
  }

  String _buildYamlConfig() {
    final params = GeneratorParams(
      urlTest: _urlTestController.text,
      defaultNameserver: _defaultNsController.text,
      nameserver: _nameserverController.text,
      proxyServerNameserver: _proxyNsController.text,
      mtu: _mtuController.text.trim(),
      tunStack: _tunStack,
      providerMode: _providerMode,
      providerExclude: _providerExclude,
      providerUrl: _providerUrlController.text,
      providerInterval:
          int.tryParse(_providerIntervalController.text) ?? 86400,
      // Probe-решение union: панель режет список под подменным UA —
      // провайдеру вписан свой полный UA (state.dart уважает свой header).
      providerUa: _providerMode
          ? (_fullListUaByUrl[_providerUrlController.text.trim()] ?? '')
          : '',
      reserveUas: Map.of(_fullListUaByUrl),
      reserveEnabled: _reserveEnabled,
      reserveSubscriptions: _reserveSubs
          .map(
            (sub) => <String, String>{
              'url': sub['url']?.text ?? '',
              'interval': sub['interval']?.text ?? '',
              'exclude': sub['exclude']?.text ?? '',
            },
          )
          .toList(),
      reservePrimaryNode: _reservePrimary,
      reserveHealthInterval:
          int.tryParse(_reserveHealthController.text) ?? 300,
      proxies: _proxies,
      chains: _chains,
      ruleCategories: _ruleCategories.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList(),
      servicePresets: _servicePresets.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList(),
      cdnPresets: _cdnPresets.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList(),
      ruUnblock: _ruUnblock,
      customRules: _parseCustomRules(),
    );
    // Маркер с параметрами сборки в шапке YAML: профиль затем можно
    // пересобрать одним тапом (меню карточки на странице
    // «Конфигурации») актуальной версией генератора.
    return embedGeneratorMarker(buildConfig(params), params);
  }

  // ---------------- Шаблоны генератора ----------------

  Future<SharedPreferences?> _prefs() =>
      Preferences().sharedPreferencesCompleter.future;

  Future<void> _loadTemplates() async {
    try {
      final prefs = await _prefs();
      final raw = prefs?.getStringList(_kPrefsTemplatesKey) ?? const [];
      final loaded = <Map<String, dynamic>>[];
      for (final item in raw) {
        try {
          final decoded = jsonDecode(item);
          if (decoded is Map<String, dynamic> &&
              decoded['name'] is String &&
              decoded['data'] is Map) {
            loaded.add(decoded);
          }
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _templates
          ..clear()
          ..addAll(loaded);
      });
    } catch (_) {}
  }

  Future<void> _persistTemplates() async {
    try {
      final prefs = await _prefs();
      await prefs?.setStringList(
        _kPrefsTemplatesKey,
        _templates.map(jsonEncode).toList(),
      );
    } catch (_) {}
  }

  Map<String, dynamic> _currentTemplateData() {
    return <String, dynamic>{
      'urlTest': _urlTestController.text,
      'defaultNameserver': _defaultNsController.text,
      'nameserver': _nameserverController.text,
      'proxyServerNameserver': _proxyNsController.text,
      'mtu': _mtuController.text,
      'tunStack': _tunStack,
      'providerMode': _providerMode,
      'providerUrl': _providerUrlController.text,
      'providerInterval': _providerIntervalController.text,
      'ruUnblock': _ruUnblock,
      'ruleCategories': _ruleCategories.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList(),
      'servicePresets': _servicePresets.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList(),
      'cdnPresets':
          _cdnPresets.entries.where((e) => e.value).map((e) => e.key).toList(),
      'customRules': _customRulesController.text,
    };
  }

  void _applyTemplateData(Map<String, dynamic> data) {
    setState(() {
      // Шаблон = сборка с нуля: исключения из удаления мёртвых нод
      // (dead_nodes) не наследуются. Пересборка ставит их обратно
      // сразу после этого вызова (см. _hydrateForRebuild).
      _providerExclude = '';
      _urlTestController.text = data['urlTest']?.toString() ?? '';
      _defaultNsController.text = data['defaultNameserver']?.toString() ?? '';
      _nameserverController.text = data['nameserver']?.toString() ?? '';
      _proxyNsController.text =
          data['proxyServerNameserver']?.toString() ?? '';
      _mtuController.text = data['mtu']?.toString() ?? '';
      _tunStack = const ['mips', 'gvisor', 'system', 'mixed']
              .contains(data['tunStack'])
          ? data['tunStack'] as String
          : 'gvisor';
      _providerMode = data['providerMode'] == true;
      _providerUrlController.text = data['providerUrl']?.toString() ?? '';
      _providerIntervalController.text =
          data['providerInterval']?.toString() ?? '86400';
      _ruUnblock = data['ruUnblock'] is bool ? data['ruUnblock'] as bool : true;
      // Совместимость: в шаблонах старой версии ключ назывался
      // providerSets и вёл набор вендоров — категориям оттуда брать
      // нечего, поэтому при отсутствии нового ключа категории не трогаем.
      if (data['ruleCategories'] is List) {
        final categories = {
          ...(data['ruleCategories'] as List).whereType<String>(),
        };
        _ruleCategories.updateAll((key, _) => categories.contains(key));
      }
      final servicePresets = {
        if (data['servicePresets'] is List)
          ...(data['servicePresets'] as List).whereType<String>(),
      };
      final cdnPresets = {
        if (data['cdnPresets'] is List)
          ...(data['cdnPresets'] as List).whereType<String>(),
      };
      _servicePresets.updateAll((key, _) => servicePresets.contains(key));
      _cdnPresets.updateAll((key, _) => cdnPresets.contains(key));
      _customRulesController.text = data['customRules']?.toString() ?? '';
      // Резерв применяется только когда данные его несут (пересборка
      // профиля — вызов из initState, живых виджетов ещё нет). Шаблоны
      // настроек резерв не сохраняют и его не трогают.
      if (data.containsKey('reserveEnabled')) {
        _reserveEnabled = data['reserveEnabled'] == true;
        _reserveHealthController.text =
            data['reserveHealthInterval']?.toString() ?? '300';
        _reservePrimary = data['reservePrimaryNode']?.toString() ?? '';
        _reserveSubs.clear();
        if (data['reserveSubscriptions'] is List) {
          for (final item
              in (data['reserveSubscriptions'] as List).whereType<Map>()) {
            _reserveSubs.add({
              'url': TextEditingController(text: '${item['url'] ?? ''}'),
              'interval': TextEditingController(
                text: '${item['interval'] ?? '86400'}',
              ),
              'exclude': TextEditingController(text: '${item['exclude'] ?? ''}'),
            });
          }
        }
      }
      for (final field in const [
        _kFieldDefaultNs,
        _kFieldNameserver,
        _kFieldProxyNs,
      ]) {
        _dnsSelection[field] = _dnsKeyForText(_dnsControllerFor(field).text);
      }
    });
  }

  Future<void> _saveTemplateAs() async {
    final suggested = 'Мой вариант ${_templates.length + 1}';
    final name = await globalState.showCommonDialog<String>(
      dismissible: false,
      child: _TemplateNameDialog(suggestedName: suggested),
    );
    final trimmed = name?.trim();
    if (trimmed == null || trimmed.isEmpty || !mounted) return;
    setState(() {
      _templates.removeWhere((t) => t['name'] == trimmed);
      _templates.add({'name': trimmed, 'data': _currentTemplateData()});
      _selectedTemplateName = trimmed;
    });
    await _persistTemplates();
    if (!mounted) return;
    context.showNotifier('Шаблон «$trimmed» сохранён');
  }

  void _onTemplateSelected(String? name) {
    if (name == null || name == _selectedTemplateName) return;
    Map<String, dynamic>? tpl;
    for (final item in _templates) {
      if (item['name'] == name) {
        tpl = item;
        break;
      }
    }
    if (tpl == null) return;
    _applyTemplateData(Map<String, dynamic>.from(tpl['data'] as Map));
    setState(() {
      _selectedTemplateName = name;
    });
    context.showNotifier('Шаблон «$name» применён');
  }

  Future<void> _deleteSelectedTemplate() async {
    final name = _selectedTemplateName;
    if (name == null) return;
    setState(() {
      _templates.removeWhere((t) => t['name'] == name);
      _selectedTemplateName = null;
    });
    await _persistTemplates();
    if (!mounted) return;
    context.showNotifier('Шаблон «$name» удалён');
  }

  Widget _templateControls() {
    final items = <DropdownMenuItem<String>>[
      const DropdownMenuItem(
        value: '',
        child: Text(
          _kNoTemplateLabel,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      for (final tpl in _templates)
        DropdownMenuItem(
          value: tpl['name'] as String,
          child: Text(
            tpl['name'] as String,
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];
    return Row(
      children: [
        Expanded(
          child: InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Сохранённые шаблоны',
              border: OutlineInputBorder(),
            ),
            child: DropdownButton<String>(
              value: _selectedTemplateName ?? '',
              isExpanded: true,
              isDense: true,
              underline: const SizedBox.shrink(),
              items: items,
              onChanged: _onTemplateSelected,
            ),
          ),
        ),
        IconButton(
          tooltip: 'Сохранить текущие настройки как шаблон',
          onPressed: _saveTemplateAs,
          icon: const Icon(Icons.bookmark_add_outlined),
        ),
        IconButton(
          tooltip: 'Удалить выбранный шаблон',
          onPressed: _selectedTemplateName == null
              ? null
              : _deleteSelectedTemplate,
          icon: const Icon(Icons.bookmark_remove_outlined),
        ),
      ],
    );
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  // ---------------- DNS ----------------

  // Синхронизация «пресет ↔ текст» как в веб-генераторе: текст совпадает
  // со значением пресета → этот пресет; пусто → «По умолчанию»;
  // иначе → «Свой вариант».
  String _dnsKeyForText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return _kDnsPresetDefault;
    for (final preset in _kDnsPresets) {
      if (preset.value == trimmed) return preset.key;
    }
    return _kDnsPresetCustom;
  }

  TextEditingController _dnsControllerFor(String field) {
    switch (field) {
      case _kFieldDefaultNs:
        return _defaultNsController;
      case _kFieldNameserver:
        return _nameserverController;
      default:
        return _proxyNsController;
    }
  }

  void _selectDnsPreset(String field, String? key) {
    if (key == null) return;
    setState(() {
      _dnsSelection[field] = key;
      if (key == _kDnsPresetDefault) {
        // «По умолчанию» = пустое поле: buildConfig возьмёт kDefaultDnsValues.
        _dnsControllerFor(field).text = '';
      } else if (key != _kDnsPresetCustom) {
        // «Свой вариант» — текст не трогаем.
        for (final preset in _kDnsPresets) {
          if (preset.key == key) {
            _dnsControllerFor(field).text = preset.value;
            break;
          }
        }
      }
    });
  }

  void _onDnsTextChanged(String field, String text) {
    final key = _dnsKeyForText(text);
    if (_dnsSelection[field] != key) {
      setState(() {
        _dnsSelection[field] = key;
      });
    }
  }

  // ---------------- UI ----------------

  Widget _section(String title, List<Widget> children) {
    // 1.19.5: «сырая» Card без явного цвета отрисовывается светлой в тёмной
    // теме (обёртка AdaptiveSheetScaffold/commonScaffold). CommonCard(filled)
    // — тот же виджет, что на странице DNS-статистики, — рендерится корректно.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: CommonCard(
        type: CommonCardType.filled,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              ...children,
            ],
          ),
        ),
      ),
    );
  }

  Widget _dnsField({
    required String field,
    required String title,
    required String subtitle,
    required String hint,
  }) {
    final hintColor = Theme.of(context).hintColor;
    final items = <DropdownMenuItem<String>>[
      const DropdownMenuItem(
        value: _kDnsPresetDefault,
        child: Text('— По умолчанию (пусто) —', overflow: TextOverflow.ellipsis),
      ),
      for (final preset in _kDnsPresets)
        DropdownMenuItem(
          value: preset.key,
          child: Text(preset.label, overflow: TextOverflow.ellipsis),
        ),
      const DropdownMenuItem(
        value: _kDnsPresetCustom,
        child: Text('✏️ Свой вариант', overflow: TextOverflow.ellipsis),
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(subtitle, style: TextStyle(fontSize: 12, color: hintColor)),
        const SizedBox(height: 8),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: 'Пресет',
            border: OutlineInputBorder(),
          ),
          child: DropdownButton<String>(
            value: _dnsSelection[field] ?? _kDnsPresetDefault,
            isExpanded: true,
            isDense: true,
            underline: const SizedBox.shrink(),
            items: items,
            onChanged: (key) => _selectDnsPreset(field, key),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _dnsControllerFor(field),
          onChanged: (text) => _onDnsTextChanged(field, text),
          minLines: 1,
          maxLines: 2,
          decoration: InputDecoration(
            labelText: 'Серверы (через запятую)',
            hintText: hint,
            border: const OutlineInputBorder(),
          ),
        ),
      ],
    );
  }

  OutlineInputBorder _genFieldBorder({double width = 1}) {
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(
        color: Theme.of(context).colorScheme.outlineVariant,
        width: width,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 1.19.5: глобальная тема рисует все поля filled и с невидимым бордером —
    // в генераторе это выглядит как серые пустые блоки. Явная outlined-тема
    // для всех полей экрана правится одной заменой.
    return Theme(
      data: Theme.of(context).copyWith(
        inputDecorationTheme: InputDecorationTheme(
          filled: false,
          border: _genFieldBorder(),
          enabledBorder: _genFieldBorder(),
          focusedBorder: _genFieldBorder(width: 2),
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.only(bottom: 32, top: 4),
        children: [
          if (_isRebuild)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Card(
                margin: EdgeInsets.zero,
                color: Theme.of(context).colorScheme.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      Icon(
                        Icons.edit_note,
                        color: Theme.of(
                          context,
                        ).colorScheme.onSecondaryContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Редактирование профиля '
                          '«${widget.rebuildProfile!.label ?? widget.rebuildProfile!.id}»: '
                          'при сохранении конфиг будет пересобран.',
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(context)
                                .colorScheme
                                .onSecondaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          _section('1. Источники прокси', [
            // 1.19.5: многострочная подсказка TextField игнорирует maxLines и
            // раздувает поле в пустой блок на пол-экрана. Подсказка — одна
            // строка, полный формат — отдельным текстом под полем.
            TextField(
              controller: _linksController,
              maxLines: 8,
              minLines: 4,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(
                hintText: 'vless://… ss://… hy2://… wg://… или URL подписки',
                hintMaxLines: 2,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'По одной в строке: vless://… trojan://… ss://… ssr://… '
              'hy2://… tuic://… anytls://… vmess://… hysteria://… warp://… '
              'masque://… awg://… wg://… socks5://… http(s)://…\n'
              'URL подписки (https://…) — будет скачана автоматически; можно '
              'вставить конфиг WireGuard / AmneziaWG ([Interface]…[Peer]).',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).hintColor,
              ),
            ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: _importFile,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Импорт файла'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _parsing ? null : _parseSources,
                  icon: const Icon(Icons.bolt),
                  label: const Text('Разобрать'),
                ),
              ],
            ),
            if (_parsing)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Row(
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 12),
                    Text('Обработка источников…'),
                  ],
                ),
              )
            else ...[
              const SizedBox(height: 8),
              Text(
                _proxies.isEmpty
                    ? 'Прокси не добавлены'
                    : 'Разобрано прокси: ${_proxies.length} (дубли удалены)',
                style: TextStyle(color: Theme.of(context).colorScheme.secondary),
              ),
              if (_pendingUrls.isNotEmpty)
                Text(
                  'Не скачано подписок: ${_pendingUrls.length} — '
                  'нажмите «Разобрать», чтобы скачать',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.tertiary,
                    fontSize: 13,
                  ),
                ),
              for (final problem in _problems)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    problem,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 13,
                    ),
                  ),
                ),
            ],
            if (_proxies.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    // Показываем все ноды без ограничения: у каждой чипа
                    // крестик — ноду можно удалить до создания профиля.
                    for (var i = 0; i < _proxies.length; i++)
                      InputChip(
                        label: Text('${_proxies[i]['name']}'),
                        visualDensity: VisualDensity.compact,
                        onDeleted: () => _deleteProxy(i),
                      ),
                  ],
                ),
              ),
          ]),
          _section('2. Цепочки (dialer-proxy)', [
            if (_chains.isEmpty)
              const Text(
                'Цепочки не заданы. Каждая цепочка создаёт каскад прокси: '
                'трафик проходит через узлы по порядку.',
                style: TextStyle(fontSize: 13),
              ),
            for (var i = 0; i < _chains.length; i++)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.link),
                title: Text(_chains[i].join('  →  ')),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () {
                    setState(() {
                      _chains.removeAt(i);
                    });
                  },
                ),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _proxies.isEmpty ? null : _addChain,
              icon: const Icon(Icons.add),
              label: const Text('Добавить цепочку'),
            ),
          ]),
          _section('3. Категории правил', [
            Text(
              'Один дедуплицированный набор списков вместо трёх вендорских '
              'пакетов. Категория добавляет и провайдеров, и свои правила; '
              'выключенная категория не качается и не попадает в конфиг.',
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 4),
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.lock_outline, size: 20),
              title: const Text('База (киллсвитч, приватные сети)'),
              subtitle: const Text(
                'Всегда включена: private → DIRECT, блок IPv6 и QUIC',
              ),
            ),
            for (final entry in _ruleCategories.entries)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(kCategoryLabels[entry.key] ?? entry.key),
                subtitle: Text(
                  _categoryProvidersSummary(entry.key),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                value: entry.value,
                onChanged: (checked) {
                  setState(() {
                    _ruleCategories[entry.key] = checked ?? false;
                  });
                },
              ),
          ]),
          _section('4. Пресеты сервисов', [
            for (final entry in _servicePresets.entries)
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(kPresetLabels[entry.key] ?? entry.key),
                value: entry.value,
                onChanged: (checked) {
                  setState(() {
                    _servicePresets[entry.key] = checked;
                  });
                },
              ),
          ]),
          _section('5. CDN-провайдеры', [
            for (final entry in _cdnPresets.entries)
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(kCdnLabels[entry.key] ?? entry.key),
                value: entry.value,
                onChanged: (checked) {
                  setState(() {
                    _cdnPresets[entry.key] = checked;
                  });
                },
              ),
          ]),
          _section('6. Разблокировка RU', [
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Разблокировка заблокированных RU-ресурсов'),
              subtitle: const Text(
                're-filter, ru-inline-banned, inline-blocked-ips',
              ),
              value: _ruUnblock,
              onChanged: (checked) {
                setState(() {
                  _ruUnblock = checked;
                });
              },
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _customRulesController,
              maxLines: 4,
              minLines: 2,
              decoration: const InputDecoration(
                labelText: 'Свои правила',
                hintText: 'TYPE,value,action — по одному в строке',
                hintMaxLines: 2,
                border: OutlineInputBorder(),
              ),
            ),
          ]),
          _section('7. DNS', [
            Text(
              'Глобальные DNS конфига — как «Шаг 1: DNS» в веб-генераторе. '
              'Пустое поле = значения веб-генератора по умолчанию. В РФ '
              'зарубежные DoH/DoT (AdGuard, Google, Cloudflare) часто '
              'блокируются — для работы без VPN выбирайте Яндекс-пресеты. '
              'Подстраховка: приложение и так добавляет tls://77.88.8.8 '
              'в готовый конфиг (фикс v2), но основной nameserver лучше '
              'сразу выбрать доступным.',
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 12),
            _dnsField(
              field: _kFieldDefaultNs,
              title: 'Default Nameserver — начальный DNS',
              subtitle:
                  'Резолвит доменные имена основного DNS при старте. '
                  'Пусто — Cloudflare + AdGuard + Google (IP-адреса).',
              hint:
                  'tls://1.1.1.1#skip-cert-verify=true, '
                  'https://94.140.14.14/dns-query#skip-cert-verify=true, '
                  'https://8.8.8.8/dns-query#skip-cert-verify=true',
            ),
            const SizedBox(height: 16),
            _dnsField(
              field: _kFieldNameserver,
              title: 'Nameserver — основные DNS',
              subtitle:
                  'Основные DNS-серверы конфига. Пусто — AdGuard DoT '
                  '(в РФ часто заблокирован).',
              hint:
                  'tls://77.88.8.8#skip-cert-verify=true, '
                  'tls://77.88.8.1#skip-cert-verify=true',
            ),
            const SizedBox(height: 16),
            _dnsField(
              field: _kFieldProxyNs,
              title: 'Proxy-server Nameserver — DNS для прокси',
              subtitle:
                  'Резолв доменов самих прокси-нод; если он мёртв, VPN не '
                  'поднимается вовсе. Пусто — Cloudflare + AdGuard + Google.',
              hint:
                  'tls://1.1.1.1#skip-cert-verify=true, '
                  'https://94.140.14.14/dns-query#skip-cert-verify=true, '
                  'https://8.8.8.8/dns-query#skip-cert-verify=true',
            ),
          ]),
          _section('8. Резерв (fallback)', [
            Text(
              'Группа «🆘 Резерв» (тип fallback): ядро само держит первую '
              'живую ноду и переключается при отвале. Приоритет: твои '
              'ноды (выбранная «основная» — первой), затем подписки по '
              'порядку (пассивная проверка при ошибке дайла + периодические '
              'пробы). В «🛡️ VPN» она станет выбором по умолчанию, '
              '«⚡️ Авто» и сервисные группы останутся только на твоих '
              'нодах. Правила конфига не меняются.',
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Включить резерв'),
              subtitle: const Text('Выключено — конфиг собирается как раньше'),
              value: _reserveEnabled,
              onChanged: (value) {
                setState(() => _reserveEnabled = value);
              },
            ),
            if (_reserveEnabled) ...[
              const SizedBox(height: 4),
              if (_reserveSubs.isEmpty)
                Text(
                  'Подписок пока нет — добавьте хотя бы одну.',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              for (var i = 0; i < _reserveSubs.length; i++) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        children: [
                          TextField(
                            controller: _reserveSubs[i]['url'],
                            keyboardType: TextInputType.url,
                            decoration: InputDecoration(
                              labelText: 'Подписка ${i + 1} — URL',
                              border: const OutlineInputBorder(),
                              helperMaxLines: 2,
                              helperText:
                                  'YAML / share-ссылки. Приоритет ${i + 1}: '
                                  'порядок строк = порядок перебора',
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextField(
                            controller: _reserveSubs[i]['interval'],
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Интервал обновления, сек',
                              border: OutlineInputBorder(),
                              helperText: 'Пусто — сутки (86400)',
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextField(
                            controller: _reserveSubs[i]['exclude'],
                            decoration: const InputDecoration(
                              labelText: 'Исключить по имени (regex)',
                              border: OutlineInputBorder(),
                              helperMaxLines: 3,
                              helperText:
                                  'Ноды, чьё имя совпало, выкидываются из '
                                  'подписки. Напр.: expire|剩余|官网|traf',
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Удалить подписку',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => _removeReserveSub(i),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              OutlinedButton.icon(
                onPressed: _addReserveSub,
                icon: const Icon(Icons.add),
                label: const Text('Добавить подписку'),
              ),
              const SizedBox(height: 12),
              if (!_providerMode && _proxies.isNotEmpty) ...[
                InputDecorator(
                  decoration: const InputDecoration(
                    labelText: 'Основная нода — приоритет 1',
                    border: OutlineInputBorder(),
                    helperMaxLines: 2,
                    helperText:
                        'Опционально: эта нода первая, затем твои '
                        'остальные, затем подписки по порядку',
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _staticProxyNames.contains(_reservePrimary)
                          ? _reservePrimary
                          : '',
                      isExpanded: true,
                      isDense: true,
                      items: [
                        const DropdownMenuItem<String>(
                          value: '',
                          child: Text('Не использовать'),
                        ),
                        ..._staticProxyNames.map(
                          (name) => DropdownMenuItem<String>(
                            value: name,
                            child: Text(name, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                      ],
                      onChanged: (value) {
                        setState(() => _reservePrimary = value ?? '');
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              TextField(
                controller: _reserveHealthController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Интервал проверки, сек',
                  border: OutlineInputBorder(),
                  helperText: 'Пусто — 300 (5 минут)',
                ),
              ),
              if (_providerMode)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'В режиме provider статических нод нет — приоритет '
                    'начнётся с первой подписки, а группы (включая '
                    '«⚡️ Авто») возьмут ноды основного провайдера.',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                ),
            ],
          ]),
          _section('9. Настройки', [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Встроить в конфиг')),
                ButtonSegment(value: true, label: Text('Подписка (provider)')),
              ],
              selected: {_providerMode},
              onSelectionChanged: (selection) {
                setState(() {
                  _providerMode = selection.first;
                });
              },
            ),
            const SizedBox(height: 8),
            Text(
              _providerMode
                  ? 'Прокси берутся с URL подписки: ядро само скачает и будет '
                        'обновлять их. Раздел 1 в этом режиме не используется.'
                  : 'Прокси, разобранные в разделе 1, записываются в конфиг '
                        'напрямую (без автообновления).',
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 12),
            if (_providerMode) ...[
              TextField(
                controller: _providerUrlController,
                decoration: const InputDecoration(
                  labelText: 'URL подписки (YAML с proxies)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _providerIntervalController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Интервал обновления, сек',
                  border: OutlineInputBorder(),
                  helperText: 'Пусто — сутки (86400)',
                ),
              ),
              // Заголовки подмены клиента (UA/X-Hwid/device) в генераторе
              // не настраиваются: подмена — глобальная настройка приложения
              // (Настройки → Общие → «Подмена клиента подписок») и
              // применяется ко всем подпискам автоматически.
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _urlTestController,
              decoration: const InputDecoration(
                labelText: 'URL для проверки доступности',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _mtuController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'MTU для TUN',
                border: OutlineInputBorder(),
                helperText: 'Пусто — по умолчанию ядра',
              ),
            ),
            const SizedBox(height: 8),
            // Выбор TUN-стека: попадает в tun.stack собранного конфига.
            // mips (mihomo IP stack) в текущем ядре работает как gvisor:
            // при сохранении профиля normalizeMipsStackConfig (utils.dart)
            // пишет в файл gvisor, на выгрузке в ядро страхует getRealTun.
            InputDecorator(
              decoration: const InputDecoration(
                labelText: 'Стек TUN',
                border: OutlineInputBorder(),
                helperText:
                    'Как ядро обрабатывает трафик внутри TUN-интерфейса',
              ),
              child: DropdownButton<String>(
                value: _tunStack,
                isExpanded: true,
                isDense: true,
                underline: const SizedBox.shrink(),
                items: const [
                  DropdownMenuItem(
                    value: 'mips',
                    child: Text('MIPS — mihomo IP stack (работает как gVisor)'),
                  ),
                  DropdownMenuItem(
                    value: 'gvisor',
                    child: Text('gVisor — программный стек (надёжный)'),
                  ),
                  DropdownMenuItem(
                    value: 'system',
                    child: Text('System — системный стек (быстрее)'),
                  ),
                  DropdownMenuItem(
                    value: 'mixed',
                    child: Text('Mixed — гибридный (системный TCP + gVisor UDP)'),
                  ),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _tunStack = v);
                },
              ),
            ),
          ]),
          _section('10. Шаблон', [
            Text(
              'Сохраните текущие галочки, DNS и настройки как шаблон и '
              'применяйте одним тапом. Ссылки и прокси в шаблон не входят.',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).hintColor,
              ),
            ),
            const SizedBox(height: 12),
            _templateControls(),
          ]),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
              ),
              onPressed: _isRebuild ? _rebuildProfile : _createProfile,
              icon: Icon(
                _isRebuild ? Icons.auto_fix_high : Icons.rocket_launch,
              ),
              label: Text(
                _isRebuild ? 'Пересобрать профиль' : 'Создать профиль в BettboxR',
                style: const TextStyle(fontSize: 16),
              ),
            ),
          ),
          ],
        ),
      );
  }
}

// Диалог имени нового конфига: предложено автогенерированное имя
// («BettboxR-ДД.ММ ЧЧ:ММ»), его можно сразу заменить. Пустое значение
// при сохранении подменяется предложенным по умолчанию, «Отмена»
// закрывает диалог без создания профиля.
class _ProfileNameDialog extends StatefulWidget {
  final String suggestedName;

  const _ProfileNameDialog({required this.suggestedName});

  @override
  State<_ProfileNameDialog> createState() => _ProfileNameDialogState();
}

class _ProfileNameDialogState extends State<_ProfileNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.suggestedName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CommonDialog(
      title: 'Имя конфига',
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        TextButton(
          onPressed: () {
            final text = _controller.text.trim();
            Navigator.of(
              context,
            ).pop(text.isEmpty ? widget.suggestedName : text);
          },
          child: const Text('Сохранить'),
        ),
      ],
      child: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 60,
        decoration: const InputDecoration(
          border: OutlineInputBorder(),
          labelText: 'Имя',
          counterText: '',
        ),
      ),
    );
  }
}

// Диалог названия шаблона генератора: предложено «Мой вариант N»,
// его можно заменить; пустое значение подменяется предложенным.
class _TemplateNameDialog extends StatefulWidget {
  final String suggestedName;

  const _TemplateNameDialog({required this.suggestedName});

  @override
  State<_TemplateNameDialog> createState() => _TemplateNameDialogState();
}

class _TemplateNameDialogState extends State<_TemplateNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.suggestedName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CommonDialog(
      title: 'Название шаблона',
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        TextButton(
          onPressed: () {
            final text = _controller.text.trim();
            Navigator.of(
              context,
            ).pop(text.isEmpty ? widget.suggestedName : text);
          },
          child: const Text('Сохранить'),
        ),
      ],
      child: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(
          border: OutlineInputBorder(),
          labelText: 'Название',
          counterText: '',
        ),
      ),
    );
  }
}


