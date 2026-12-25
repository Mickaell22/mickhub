// Fallos encontrados usando la app a mano como distintos usuarios (25/12/2026):
// nombres con corchetes y tildes, commits en medio de un conflicto, revertir.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/change_groups.dart';
import 'package:mickhub/git.dart';
import 'package:mickhub/hook_rules.dart';

const id = ['-c', 'user.name=t', '-c', 'user.email=t@t'];

void main() {
  late String r;
  File f(String p) => File('$r/$p')..parent.createSync(recursive: true);
  Future<Set<String>> changed() async => {for (final f in await status(r)) f.path};
  Future<void> save(String m) async {
    await git(['add', '-A'], cwd: r);
    await git([...id, 'commit', '-qm', m], cwd: r);
  }

  setUp(() async {
    final d = await Directory.systemTemp.createTemp('mickhub_usuarios');
    addTearDown(() => d.delete(recursive: true));
    r = d.path;
    await git(['init', '-q', '-b', 'main'], cwd: r);
    f('[R].sql').writeAsStringSync('1\n');
    f('R.sql').writeAsStringSync('1\n');
    f('año ñ.sql').writeAsStringSync('1\n');
    await save('base');
  });

  test('commitear, descartar o apartar [R].sql no toca R.sql', () async {
    f('[R].sql').writeAsStringSync('mío\n');
    f('R.sql').writeAsStringSync('no subir\n');
    await commit(r, ['[R].sql'], 'solo corchetes', '', identity: id);
    expect(await changed(), {'R.sql'});
    f('[R].sql').writeAsStringSync('otra vez\n');
    await discard(r, const FileChange('[R].sql', FileStatus.modified));
    expect(f('R.sql').readAsStringSync(), 'no subir\n');
    f('[R].sql').writeAsStringSync('apartar\n');
    await shelve(r, 'x', ['[R].sql']);
    expect(await changed(), {'R.sql'});
  });

  test('proteger un archivo nuevo con comodines en el nombre lo saca de Cambios', () async {
    const names = ['[Local].[config].sql', r'a\b*?.txt', 'fin con espacio ', 'ñ.txt'];
    for (final n in names) {
      f(n).writeAsStringSync('local');
      await protect(r, FileChange(n, FileStatus.added));
    }
    expect(await changed(), isEmpty);
    final list = await protectedFiles(r);
    expect(list.map((p) => p.path), names);
    for (final p in list) {
      await unprotect(r, p);
    }
    expect(await changed(), names.toSet());
  });

  test('lo protegido con una versión vieja (sin escapar) queda protegido al leerlo', () async {
    f('[Local].sql').writeAsStringSync('clave');
    f('.git/info/exclude').writeAsStringSync('$excludeMarker\n/[Local].sql\n');
    expect(await changed(), {'[Local].sql'});
    final p = (await protectedFiles(r)).single;
    expect([p.path, await changed()], ['[Local].sql', <String>{}]);
    await unprotect(r, p);
    expect(await changed(), {'[Local].sql'});
  });

  test('un protegido con tildes se lista bien y se puede desproteger', () async {
    f('año ñ.sql').writeAsStringSync('2\n');
    await protect(r, const FileChange('año ñ.sql', FileStatus.modified));
    final p = (await protectedFiles(r)).single;
    expect(p.path, 'año ñ.sql');
    await unprotect(r, p);
    expect(await changed(), {'año ñ.sql'});
  });

  test('apartar y recuperar archivos con tildes, comillas o corchetes no pierde nada', () async {
    const names = ['docs/año nuevo.md', 'con "comillas".txt', 'src/[id]/page.tsx'];
    for (final n in names) {
      f(n).writeAsStringSync('trabajo en $n');
    }
    f('año ñ.sql').writeAsStringSync('2\n');
    await shelve(r, 'x', [...names, 'año ñ.sql']);
    expect(await changed(), isEmpty);
    final res = await unshelve(r, (await shelves(r)).single);
    expect(res.skipped, isEmpty);
    expect(await changed(), {...names, 'año ñ.sql'});
    expect(f(names.first).readAsStringSync(), 'trabajo en ${names.first}');
  });

  /// Dos commits sobre la misma línea: revertir el primero choca con el segundo.
  Future<String> clash() async {
    f('R.sql').writeAsStringSync('2\n');
    await save('dos');
    final h = (await git(['rev-parse', 'HEAD'], cwd: r)).trim();
    f('R.sql').writeAsStringSync('3\n');
    await save('tres');
    await expectLater(revertCommit(r, h, identity: id), throwsA(isA<GitException>()));
    return h;
  }

  test('revertir con conflicto: se reconoce, no deja commitear las marcas y se aborta', () async {
    await clash();
    expect(await mergeState(r), MergeState.revert);
    await expectLater(commit(r, ['R.sql'], 'con marcas', '', identity: id), throwsA(isA<GitException>()));
    await abortMerge(r, MergeState.revert);
    expect([await mergeState(r), await changed(), f('R.sql').readAsStringSync()], [MergeState.none, <String>{}, '3\n']);
  });

  test('revertir con conflicto: terminar con una versión o la otra', () async {
    for (final (mine, text) in [(true, '3\n'), (false, 'antes\n')]) {
      f('R.sql').writeAsStringSync('antes\n');
      await save('antes');
      await clash();
      await resolveWith(r, 'R.sql', mine: mine, state: MergeState.revert);
      await finishMerge(r, MergeState.revert, identity: id);
      expect([await mergeState(r), await changed(), f('R.sql').readAsStringSync()], [MergeState.none, <String>{}, text]);
    }
  });

  test('pull con cambios que chocan: al resolver el último se cierra solo, sin dejar el autostash', () async {
    await git(['switch', '-qc', 'otra'], cwd: r);
    f('R.sql').writeAsStringSync('remoto\n');
    await save('remoto');
    await git(['switch', '-q', 'main'], cwd: r);
    f('R.sql').writeAsStringSync('mío\n');
    await git([...id, 'merge', '--autostash', 'otra'], cwd: r, okCodes: {0, 1});
    expect(await mergeState(r), MergeState.stash);
    await resolveWith(r, 'R.sql', mine: true, state: MergeState.stash);
    await settleStash(r, MergeState.stash);
    expect([await mergeState(r), await shelves(r), f('R.sql').readAsStringSync()], [MergeState.none, isEmpty, 'mío\n']);
  });

  test('conflicto donde un lado borró el archivo: las dos versiones se pueden elegir', () async {
    for (final mine in [true, false]) {
      f('x.txt').writeAsStringSync('1\n');
      await save('x');
      await git(['switch', '-qC', 'otra'], cwd: r);
      f('x.txt').deleteSync();
      await save('borra');
      await git(['switch', '-q', 'main'], cwd: r);
      f('x.txt').writeAsStringSync('2\n');
      await save('edita');
      await git([...id, 'merge', 'otra'], cwd: r, okCodes: {1});
      await resolveWith(r, 'x.txt', mine: mine, state: MergeState.merge);
      await finishMerge(r, MergeState.merge, identity: id);
      expect((File('$r/x.txt').existsSync(), await mergeState(r)), (mine, MergeState.none));
    }
  });

  test('deshacer un commit devuelve sus archivos al grupo y su mensaje', () async {
    f('R.sql').writeAsStringSync('2\n');
    await commit(r, ['R.sql'], 'feat: algo', 'con detalle\n\ny más', identity: id);
    final h = (await git(['rev-parse', 'HEAD'], cwd: r)).trim();
    await ChangeGroups.update(r, (g) => g.recordCommit(h, {'Reportes': ['R.sql']}));
    expect(await undoCommitGrouped(r), ('feat: algo', 'con detalle\n\ny más'));
    final g = await ChangeGroups.load(r);
    expect([g.names, g.groupOf('R.sql'), g.commits.containsKey(h)], [['Reportes'], 'Reportes', false]);
  });

  test('nombres de rama y de grupo', () {
    expect(branchName(' arreglo del login '), 'arreglo-del-login');
    expect(branchName('feat/año'), 'feat/año');
    expect(branchName('¿v2: listo? '), '¿v2-listo');
    for (final n in ['Sesión 0df6', 'sesion', 'cambios', 'Varios', 'fix', 'mis cambios', 'x']) {
      expect(vagueGroupName(n), isTrue, reason: n);
    }
    for (final n in ['Login: arreglo de sesión', 'Reportes', 'Cambios de precio', 'Release 0.1.16', 'Fix del buscador']) {
      expect(vagueGroupName(n), isFalse, reason: n);
    }
  });
}
