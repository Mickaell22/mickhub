import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/theme.dart';

void main() {
  testWidgets('el globito de una línea no se traga el clic en el campo de abajo', (t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: ghTheme(),
        home: const Scaffold(
          body: Column(
            children: [
              Hint(
                message: 'Cuenta Personal',
                child: SizedBox(width: 300, height: 16, child: Text('Commit como')),
              ),
              TextField(),
            ],
          ),
        ),
      ),
    );
    final m = await t.createGesture(kind: PointerDeviceKind.mouse);
    await m.addPointer(location: Offset.zero);
    await m.moveTo(t.getCenter(find.text('Commit como')));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Cuenta Personal'), findsOneWidget);
    final field = t.getCenter(find.byType(TextField));
    await m.moveTo(field);
    await t.pumpAndSettle();
    await m.down(field);
    await m.up();
    await t.pumpAndSettle();
    expect(t.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);
  });
}
