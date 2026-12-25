import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/summaries.dart';

/// Lo que ve el usuario cuando la API está mal puesta o falla: siempre una frase,
/// nunca una excepción de Dart.
void main() {
  Future<String> fail(String url, [String token = 't']) async {
    try {
      await SummaryApi(url, token).search();
    } on SummaryException catch (e) {
      return e.message;
    }
    return 'no falló';
  }

  Future<String> against(int status, String body, [String token = 't']) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      r.response.statusCode = status;
      r.response.write(body);
      await r.response.close();
    });
    try {
      return await fail('http://127.0.0.1:${server.port}', token);
    } finally {
      await server.close(force: true);
    }
  }

  test('direcciones mal escritas', () async {
    for (final url in ['127.0.0.1:8765', 'no es url', 'ftp://x', 'http://', 'localhost:8765']) {
      expect(await fail(url), contains('no es válida'), reason: url);
    }
    expect(await fail('http://127.0.0.1:1'), contains('No se pudo conectar'));
  });

  test('servidores que no son la API o que fallan', () async {
    expect(await against(200, '<html>login</html>'), contains('no es la API'));
    expect(await against(200, '{"ok":true}'), contains('no es la API'));
    expect(await against(200, '[{"otra":"cosa"}]'), contains('no es la API'));
    expect(await against(404, '<html>nada</html>'), contains('404'));
    expect(await against(401, '{"detail":"Token inválido"}'), contains('rechazó el token'));
    expect(await against(502, '{"detail":"DeepSeek respondió sin texto"}'), contains('sin texto'));
    expect(await against(200, '[]', 'token\ncon salto'), contains('token'));
    expect(await against(200, '[]'), 'no falló');
  });
}
