// Тесты union-пайплайна подписок генератора (Задание 1):
//  - панель режет список по User-Agent: подменные пресеты (v2ray-семейство)
//    получают 4 из 5 нод (нет TUIC), clash-UA — полный clash-YAML;
//  - parseSubscriptionBody обязан разобрать оба формата без потерь;
//  - unionProxyLists добавляет только недостающие ноды, порядок сохраняется;
//  - parseManualInput больше не молчит: непарсимые ссылки попадают
//    в droppedLog.
// Фикстуры — реальные тела подписки (base64 v2ray-формата и clash-YAML).
import 'package:bett_box/generator/generator_core.dart';
import 'package:flutter_test/flutter_test.dart';

const _kBase64FourNodes =
    'aHlzdGVyaWEyOi8vNWh1T3JRY0txTnJZajNJc0w1Uk04VGFJc3FUU21KMUFAOTQuMTgzLjIwOC4xNTY6NDQzLz9vYmZzPXNhbGFtYW5kZXImb2Jmcy1wYXNzd29yZD03dllNMjlramhEMFJldEY2SThkVVhrSkUjSHlzdGVyaWEyCnZsZXNzOi8vYTI4YzFmODgtYmFhNS00ZDUzLTg2MzYtZTA0MDgzNWFlMzdmQDk0LjE4My4yMDguMTU2OjIwNTM/ZW5jcnlwdGlvbj1ub25lJmZwPWNocm9tZSZwYXRoPSUyRmszYnBoYzM0eHQmc2VjdXJpdHk9dGxzJnR5cGU9d3MjVkxFU1MlMjBXUwp2bGVzczovL2EyOGMxZjg4LWJhYTUtNGQ1My04NjM2LWUwNDA4MzVhZTM3ZkA5NC4xODMuMjA4LjE1NjoyMDk2P2VuY3J5cHRpb249bWxrZW03Njh4MjU1MTlwbHVzLm5hdGl2ZS4xcnR0LjVqM1ljUlNKVUgyS2FfbDRZM004UldEYTJjWk9KLWdrcFhxdHFiMFFJaGcmZnA9Y2hyb21lJm1vZGU9c3RyZWFtLW9uZSZwYXRoPSUyRmNtNjlrcjBjMGImcGJrPTh5VGlSQ21yRzZERzdUT1hhRjh3ZG9ucVhFV1lBZmFEQkVJRk5aZ1dkMXcmc2VjdXJpdHk9cmVhbGl0eSZzaWQ9YTlkYjFlODEmc25pPXd3dy5taWNyb3NvZnQuY29tJnR5cGU9eGh0dHAjVkxFU1MlMjBQUQp2bGVzczovL2EyOGMxZjg4LWJhYTUtNGQ1My04NjM2LWUwNDA4MzVhZTM3ZkA5NC4xODMuMjA4LjE1NjoyMDg3P2VuY3J5cHRpb249bm9uZSZmcD1jaHJvbWUmbW9kZT1wYWNrZXQtdXAmcGF0aD0lMkYyYnVmcXpybGphJnNlY3VyaXR5PXRscyZ0eXBlPXhodHRwI1ZMRVNTJTIwQ0RO';

const _kYamlFiveNodes = '''
proxies:
  - name: Hysteria2
    type: hysteria2
    server: 94.183.208.156
    port: 443
    alpn:
      - h3
    obfs: salamander
    obfs-password: 7vYM29kjhD0RetF6I8dUXkJE
    password: qpqg6ANevJuqDfBy3HIY4Q1zwCph2nNt
  - name: TUIC
    type: tuic
    server: 94.183.208.156
    port: 8443
    alpn:
      - h3
    congestion-controller: bbr
    password: qpqg6ANevJuqDfBy3HIY4Q1zwCph2nNt
    udp-relay-mode: native
    uuid: 5725db02-8a32-4e11-99be-bda4316cc0bf
  - name: VLESS WS
    type: vless
    server: 94.183.208.156
    port: 2053
    client-fingerprint: chrome
    network: ws
    tls: true
    udp: true
    uuid: 5725db02-8a32-4e11-99be-bda4316cc0bf
    ws-opts:
      path: /k3bphc34xt
  - name: VLESS PQ
    type: vless
    server: 94.183.208.156
    port: 2096
    client-fingerprint: chrome
    encryption: mlkem768x25519plus.native.1rtt.5j3YcRSJUH2Ka_l4Y3M8RWDa2cZOJ-gkpXqtqb0QIhg
    network: xhttp
    reality-opts:
      public-key: 8yTiRCmrG6DG7TOXaF8wdonqXEWYAfaDBEIFNZgWd1w
      short-id: a9db1e81
    servername: www.microsoft.com
    tls: true
    udp: true
    uuid: 5725db02-8a32-4e11-99be-bda4316cc0bf
    xhttp-opts:
      mode: stream-one
      path: /cm69kr0c0b
  - name: VLESS CDN
    type: vless
    server: 94.183.208.156
    port: 2087
    client-fingerprint: chrome
    network: xhttp
    tls: true
    udp: true
    uuid: 5725db02-8a32-4e11-99be-bda4316cc0bf
    xhttp-opts:
      mode: packet-up
      path: /2bufqzrlja
''';

void main() {
  group('parseSubscriptionBody: подменный формат (base64, панель режет TUIC)', () {
    test('4 ноды без потерь, ничего не отброшено', () {
      final dropped = <String>[];
      final nodes = parseSubscriptionBody(_kBase64FourNodes, droppedLog: dropped);
      expect(nodes, hasLength(4));
      expect(dropped, isEmpty);
      final types = nodes.map((n) => n['type']).toSet();
      expect(types, containsAll(['hysteria2', 'vless']));
      // Reality/xhttp/ML-KEM нода дошла до конфига
      final pq = nodes.firstWhere((n) => n['name'] == 'VLESS PQ');
      expect(pq['network'], 'xhttp');
      expect((pq['reality-opts'] as Map)['public-key'], isNotEmpty);
      // TUIC в этом теле отсутствует — так отдаёт панель под v2ray-UA
      expect(nodes.any((n) => n['type'] == 'tuic'), isFalse);
    });
  });

  group('parseSubscriptionBody: clash-YAML (полный список)', () {
    test('все 5 нод, включая TUIC', () {
      final dropped = <String>[];
      final nodes = parseYamlSubscription(_kYamlFiveNodes, droppedLog: dropped);
      expect(nodes, hasLength(5));
      expect(dropped, isEmpty);
      expect(nodes.any((n) => n['type'] == 'tuic'), isTrue);
    });
  });

  group('unionProxyLists: union по UA закрывает потерю панели', () {
    test('4 подменных + полный список = 5, порядок подменного сохранён', () {
      final spoofParsed = parseSubscriptionBody(_kBase64FourNodes);
      final fullParsed = parseYamlSubscription(_kYamlFiveNodes);
      expect(spoofParsed, hasLength(4));
      expect(fullParsed, hasLength(5));

      final union = unionProxyLists(spoofParsed, fullParsed);
      expect(union, hasLength(5));
      // Первые 4 — в порядке подменного списка
      expect(union.take(4).map((n) => n['name']), spoofParsed.map((n) => n['name']));
      // Добавилась ровно TUIC
      final added = union.skip(4).toList();
      expect(added, hasLength(1));
      expect(added.first['type'], 'tuic');
      // Повторный union идемпотентен
      final union2 = unionProxyLists(union, fullParsed);
      expect(union2, hasLength(5));
    });

    test('ноды с одинаковым сервером, но разными именами не схлопываются', () {
      final a = {
        'name': 'A',
        'type': 'vless',
        'server': '1.2.3.4',
        'port': 443,
        'uuid': 'u1',
      };
      final b = {
        'name': 'B',
        'type': 'vless',
        'server': '1.2.3.4',
        'port': 443,
        'uuid': 'u1',
      };
      final union = unionProxyLists([a], [b]);
      expect(union, hasLength(2));
    });
  });

  group('droppedLog: отброшенное больше не молчит', () {
    test('непарсимая ссылка попадает в журнал отброшенного', () {
      final dropped = <String>[];
      final nodes = parseManualInput(
        'tuic2://bad-scheme-node\n'
        'vless://00000000-0000-0000-0000-000000000000@1.2.3.4:443?security=reality#OK',
        droppedLog: dropped,
      );
      // Валидная ссылка разобрана
      expect(nodes, hasLength(1));
      expect(nodes.first['name'], 'OK');
      // Битая — записана с причиной
      expect(dropped, hasLength(1));
      expect(dropped.first, contains('tuic2://bad-scheme-node'));
    });

    test('строки-не-ссылки (мусор списка) в журнал не пишутся', () {
      final dropped = <String>[];
      parseManualInput(
        'просто текст без схемы\nи ещё строка',
        droppedLog: dropped,
      );
      expect(dropped, isEmpty);
    });
  });

  group('proxyIdentityKey', () {
    test('одна нода в YAML- и URI-формате даёт один ключ', () {
      final fromUri = parseSubscriptionBody(_kBase64FourNodes)
          .firstWhere((n) => n['name'] == 'VLESS WS');
      final fromYaml = parseYamlSubscription(_kYamlFiveNodes)
          .firstWhere((n) => n['name'] == 'VLESS WS');
      expect(proxyIdentityKey(fromUri), proxyIdentityKey(fromYaml));
    });
  });
}
