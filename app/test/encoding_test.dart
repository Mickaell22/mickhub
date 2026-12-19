import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/change_groups.dart';
import 'package:mickhub/diff_view.dart';
import 'package:mickhub/git.dart';

/// Archivos en Windows-1252 (Latin-1), como los de los backends del trabajo:
/// git los entrega con bytes que no son UTF-8.
void main() {
  test('decodeGit/encodeGit no pierden bytes y readable los muestra como Windows-1252', () {
    final samples = [
      latin1.encode('año café'),
      [0x80, 0x93, 0x94, 0x81], // € “ ” y uno que Windows-1252 no define
      utf8.encode('ya es UTF-8: ñ € 😀 \u{10080}'),
      [0xC3, 0x28, 0xE2, 0x82, 0xF0, 0x9F, 0x98], // secuencias rotas y cortadas
      [0xED, 0xA0, 0x80, 0xC0, 0xAF, 0xF5, 0x80], // surrogate en UTF-8, overlong, fuera de rango
      [...utf8.encode('mezcla ñ '), ...latin1.encode('ñ')],
    ];
    for (final b in samples) {
      expect(encodeGit(decodeGit(b)), b, reason: '$b');
    }
    expect(readable(decodeGit(latin1.encode('año café'))), 'año café');
    expect(readable(decodeGit([0x80, 0x93, 0x94, 0x81])), '€“”�');
    expect(readable(decodeGit(utf8.encode('😀 \u{10080}'))), '😀 \u{10080}', reason: 'pares válidos no se tocan');
    expect(readable(decodeGit([...utf8.encode('mezcla ñ '), ...latin1.encode('ñ')])), 'mezcla ñ ñ');
  });

  test('un archivo Latin-1: diff legible, commit parcial, descartar y apartar bloques con los bytes exactos', () async {
    final r = (await Directory.systemTemp.createTemp('mickhub_latin1')).path;
    addTearDown(() => Directory(r).delete(recursive: true));
    await git(['init', '-q', '-b', 'main'], cwd: r);
    Future<void> commitAll(String m) async {
      await git(['add', '-A'], cwd: r);
      await git(['-c', 'user.name=a', '-c', 'user.email=a@x', 'commit', '-q', '-m', m], cwd: r);
    }

    final f = File('$r/Servicio.cs');
    List<int> enc(List<String> lines) => latin1.encode('${lines.join('\r\n')}\r\n');
    final base = [for (var i = 1; i <= 30; i++) '// línea $i'];
    f.writeAsBytesSync(enc(base));
    await commitAll('base');
    final edited = [...base];
    edited[1] = '// año de la campaña'; // bloque 0
    edited[25] = '// descripción del cálculo'; // bloque 1
    f.writeAsBytesSync(enc(edited));

    final change = (await status(r)).single;
    final diff = await fileDiff(r, change); // antes: FormatException
    final shown = parseDiff(diff)!.map((l) => l.text).join('\n');
    expect(shown, contains('año de la campaña'));
    expect(hunkKeys(diff).toSet().length, 2);

    // Commit solo del bloque 0: el blob guardado tiene los bytes Latin-1 exactos.
    final only0 = [...base]..[1] = edited[1];
    await commit(r, const [], 'parcial', '', identity: ['-c', 'user.name=a', '-c', 'user.email=a@x'], partial: {'Servicio.cs': selectHunks(diff, {0})!});
    expect(await blobAt(r, 'HEAD', 'Servicio.cs'), enc(only0));
    expect(f.readAsBytesSync(), enc(edited), reason: 'el archivo sigue con todo');

    // Descartar el bloque que queda (el 1): vuelve a lo commiteado.
    final rest = await fileDiff(r, (await status(r)).single);
    await discardHunks(r, rest, {0});
    expect(f.readAsBytesSync(), enc(only0));

    // Apartar un bloque y recuperarlo.
    final again = [...only0]..[25] = edited[25];
    f.writeAsBytesSync(enc(again));
    final d2 = await fileDiff(r, (await status(r)).single);
    await shelveHunks(r, 'Servicio.cs', d2, {0}, 'cálculo');
    expect(f.readAsBytesSync(), enc(only0));
    await unshelve(r, (await shelves(r)).single);
    expect(f.readAsBytesSync(), enc(again));
  });

  test('UTF-16 (los .sql de SQL Server): se lee como texto y se arma su diff para mostrar', () async {
    List<int> le(String t, {bool bom = true}) => [if (bom) ...[0xFF, 0xFE], for (final u in t.codeUnits) ...[u & 0xFF, u >> 8]];
    List<int> be(String t) => [0xFE, 0xFF, for (final u in t.codeUnits) ...[u >> 8, u & 0xFF]];
    expect(decodeUtf16(le('SELECT ñ;\r\n')), 'SELECT ñ;\r\n');
    expect(decodeUtf16(be('SELECT 1;')), 'SELECT 1;');
    expect(decodeUtf16(le('SELECT 1; -- sin BOM', bom: false)), 'SELECT 1; -- sin BOM');
    // Un binario de verdad (cabecera de PNG) no es UTF-16.
    expect(decodeUtf16([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D, 0x49, 0x48]), isNull);
    expect(decodeUtf16(utf8.encode('texto común')), isNull);

    final d = await textDiffOfUtf16('[Reportes].[pa_X].sql', le('SELECT 1;\r\nSELECT 2;\r\n'), le('SELECT 1;\r\nSELECT 3;\r\n'));
    final lines = parseDiff(d!)!;
    expect(lines.where((l) => l.kind == LineKind.delete).map((l) => l.text.trim()), ['SELECT 2;']);
    expect(lines.where((l) => l.kind == LineKind.add).map((l) => l.text.trim()), ['SELECT 3;']);
    // Archivo nuevo: todo agregado. Si un lado no es UTF-16, no se arma nada.
    expect(parseDiff((await textDiffOfUtf16('n.sql', null, le('A\nB\n')))!)!.where((l) => l.kind == LineKind.add).length, 2);
    expect(await textDiffOfUtf16('x.bin', [1, 2, 3], le('A')), isNull);
  });
}
