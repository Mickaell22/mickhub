import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/settings.dart';
import 'package:mickhub/system.dart';
import 'package:mickhub/theme.dart';
import 'package:mickhub/welcome.dart';

void main() {
  test('claudeConnected reconoce las dos formas de escribir el hook', () {
    expect(claudeConnected('{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"mickhub hook"}]}]}}'), isTrue);
    expect(claudeConnected('{"hooks":{"PreToolUse":[{"hooks":[{"command":"/home/yo/.local/bin/mickhub","args":["hook"]}]}]}}'), isTrue);
    expect(claudeConnected('{"hooks":{"PreToolUse":[]},"additionalDirectories":["/home/yo/mickhub"]}'), isFalse);
    expect(claudeConnected('{}'), isFalse);
    expect(claudeConnected('esto no es json'), isFalse);
  });

  testWidgets('la bienvenida entra en una ventana chica y no guarda una API que no respondió', (t) async {
    t.view.physicalSize = const Size(700, 420);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final s = Settings();
    await t.pumpWidget(
      MaterialApp(
        theme: ghTheme(),
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () => showWelcome(c, s, onAccounts: () {}, onClone: () {}),
            child: const Text('abrir'),
          ),
        ),
      ),
    );
    await t.tap(find.text('abrir'));
    await t.pumpAndSettle();
    Future<void> save() async {
      await t.ensureVisible(find.text('Probar y guardar'));
      await t.tap(find.text('Probar y guardar'));
      await t.pumpAndSettle();
    }

    await t.enterText(find.byType(TextField).first, '127.0.0.1:8765');
    await save();
    expect(find.textContaining('Hacen falta los dos'), findsOneWidget);
    await t.enterText(find.byType(TextField).last, 'token');
    await save();
    expect(find.textContaining('no es válida'), findsOneWidget);
    expect(s.apiUrl, isEmpty);
    expect(t.takeException(), isNull);
  });
}
