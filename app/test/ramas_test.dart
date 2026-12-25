// Ramas (renombrar, eliminar, traer), corregir el último commit y .gitignore,
// contra repos temporales con un remoto local.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mickhub/accounts.dart';
import 'package:mickhub/change_groups.dart';
import 'package:mickhub/git.dart';

const id = ['-c', 'user.name=t', '-c', 'user.email=t@t'];

void main() {
  late String r, bare;
  File f(String p) => File('$r/$p')..parent.createSync(recursive: true);
  Future<Set<String>> changed() async => {for (final f in await status(r)) f.path};
  Future<String> rev(String ref) async => (await git(['rev-parse', ref], cwd: r)).trim();
  Future<Set<String>> heads() async =>
      (await git(['for-each-ref', '--format=%(refname:short)', 'refs/heads'], cwd: bare)).trim().split('\n').toSet();
  Future<void> save(String file, String m) async {
    f(file).writeAsStringSync(m);
    await git(['add', '-A'], cwd: r);
    await git([...id, 'commit', '-qm', m], cwd: r);
  }

  /// Deja [branch] publicada en el remoto local.
  Future<void> publish(String branch) async {
    await git(['fetch', '-q', r, '$branch:$branch'], cwd: bare);
    await git(['fetch', '-q', 'origin'], cwd: r);
    await git(['branch', '-q', '-u', 'origin/$branch', branch], cwd: r);
  }

  setUp(() async {
    final d = await Directory.systemTemp.createTemp('mickhub_ramas');
    addTearDown(() => d.delete(recursive: true));
    r = '${d.path}/r';
    bare = '${d.path}/o.git';
    await git(['init', '-q', '--bare', '-b', 'main', bare], cwd: d.path);
    await git(['init', '-q', '-b', 'main', r], cwd: d.path);
    await save('a.txt', 'base');
    await git(['remote', 'add', 'origin', bare], cwd: r);
    await publish('main');
  });

  test('ownsRemote: solo GitHub propio con cuenta personal', () {
    const mine = Account(id: 'p', label: 'P', githubUser: 'Ana');
    const work = Account(id: 't', label: 'T', githubUser: 'ana-emp', azureOrgs: ['Emp']);
    expect(ownsRemote('https://github.com/ana/x.git', mine), isTrue);
    expect(ownsRemote('git@github.com:otro/x.git', mine), isFalse);
    expect(ownsRemote('https://github.com/ana-emp/x', work), isFalse);
    expect(ownsRemote('https://dev.azure.com/Emp/p/_git/x', work), isFalse);
    expect(ownsRemote('https://github.com/ana/x', null), isFalse);
    expect(ownsRemote(null, mine), isFalse);
  });

  test('ramas de todos', () {
    expect(
      [
        for (final b in ['main', 'Desarrollo', 'develop']) isSharedBranch(b),
      ],
      [true, true, true],
    );
    expect(isSharedBranch('Comercial', remoteMain: 'origin/Comercial'), isTrue);
    expect(isSharedBranch('u_Prueba', remoteMain: 'origin/main'), isFalse);
  });

  test('links del pull request', () {
    expect(newPullRequestUrl('git@github.com:a/b.git', 'feat/año', 'main'), 'https://github.com/a/b/compare/main...feat/a%C3%B1o?expand=1');
    expect(
      newPullRequestUrl('https://dev.azure.com/o/p/_git/b', 'u_X', 'desarrollo'),
      'https://dev.azure.com/o/p/_git/b/pullrequestcreate?sourceRef=u_X&targetRef=desarrollo',
    );
    expect(newPullRequestUrl('/ruta/local', 'x', 'main'), null);
  });

  test('renombrar en el remoto es todo o nada', () async {
    await git(['switch', '-qc', 'vieja'], cwd: r);
    await save('b.txt', 'b');
    await publish('vieja');
    await renameBranch(r, 'vieja', 'con espacios', remote: true);
    expect(await heads(), {'main', 'con-espacios'});
    expect((await branchState(r)).upstream, 'origin/con-espacios');
    // Alguien sube a esa rama algo que no tenemos: no se toca nada.
    final other = (await git([...id, 'commit-tree', 'main^{tree}', '-p', 'con-espacios', '-m', 'ajeno'], cwd: bare)).trim();
    await git(['update-ref', 'refs/heads/con-espacios', other], cwd: bare);
    await expectLater(renameBranch(r, 'con-espacios', 'x', remote: true), throwsA(isA<GitException>()));
    expect(
      [await heads(), await currentBranchName(r)],
      [
        {'main', 'con-espacios'},
        'con-espacios',
      ],
    );
    await git(['switch', '-q', 'main'], cwd: r);
    await expectLater(deleteBranch(r, 'con-espacios', remote: true), throwsA(isA<GitException>()));
    expect(
      [await heads(), (await allBranches(r)).$1],
      [
        {'main', 'con-espacios'},
        ['con-espacios', 'main'],
      ],
    );
  });

  test('eliminar: avisa lo que se pierde, no toca el remoto sin pedirlo y se deshace', () async {
    await git(['switch', '-qc', 'x'], cwd: r);
    await save('b.txt', 'subido');
    await publish('x');
    await save('b.txt', 'sin subir');
    await git(['switch', '-q', 'main'], cwd: r);
    expect([for (final c in await onlyInBranch(r, 'x')) c.summary], ['sin subir']);
    expect([for (final c in await onlyInBranch(r, 'x', alsoRemote: true)) c.summary], ['sin subir', 'subido']);
    final before = await rev('x');
    final sha = await deleteBranch(r, 'x');
    expect(
      [await heads(), (await allBranches(r)).$1],
      [
        {'main', 'x'},
        ['main'],
      ],
    );
    await restoreBranch(r, 'x', sha);
    expect(await rev('x'), before);
    expect((await git(['rev-parse', '--abbrev-ref', 'x@{u}'], cwd: r)).trim(), 'origin/x');
    await deleteBranch(r, 'x', remote: true);
    expect(await heads(), {'main'});
  });

  test('una rama que sigue a la principal no cuenta como publicada', () async {
    await git(['switch', '-q', '--track', '-c', 'mia', 'origin/main'], cwd: r);
    expect(await publishedSha(r, 'mia'), null);
    await git(['switch', '-q', 'main'], cwd: r);
    await deleteBranch(r, 'mia', remote: true);
    expect(await heads(), {'main'}); // la principal sigue ahí
  });

  test('traer otra rama; con conflicto queda para resolver', () async {
    await git(['switch', '-qc', 'otra'], cwd: r);
    await save('b.txt', 'b');
    await git(['switch', '-q', 'main'], cwd: r);
    expect(await commitsToMerge(r, 'otra'), 1);
    await mergeBranch(r, 'otra', identity: id);
    expect(await commitsToMerge(r, 'otra'), 0);
    await save('a.txt', 'mio');
    await git(['switch', '-q', 'otra'], cwd: r);
    await save('a.txt', 'suyo');
    await expectLater(mergeBranch(r, 'main', identity: id), throwsA(isA<GitException>()));
    expect(await mergeState(r), MergeState.merge);
  });

  test('deshacer un merge vuelve a antes de traer y conserva lo que no se commiteó', () async {
    await git(['switch', '-qc', 'otra'], cwd: r);
    await save('b.txt', 'de otro');
    await git(['switch', '-q', 'main'], cwd: r);
    await save('c.txt', 'mio');
    await mergeBranch(r, 'otra', identity: id);
    f('c.txt').writeAsStringSync('a medias');
    f('b.txt').writeAsStringSync('choca');
    await expectLater(undoLastCommit(r), throwsA(isA<GitException>()));
    await git(['checkout', '-q', '--', 'b.txt'], cwd: r);
    expect(await undoCommitGrouped(r), null);
    expect(
      [await changed(), File('$r/b.txt').existsSync()],
      [
        {'c.txt'},
        false,
      ],
    );
  });

  test('corregir el último commit suma archivos y conserva el grupo; uno subido no', () async {
    await expectLater(commit(r, [], 'otro título', '', identity: id, amend: true), throwsA(isA<GitException>()));
    await save('b.txt', 'mal escrito');
    f('c.txt').writeAsStringSync('faltaba');
    f('d.txt').writeAsStringSync('no va');
    await commit(r, ['c.txt'], 'bien escrito', '', identity: id, amend: true);
    expect((await git(['log', '--format=%s', 'origin/main..'], cwd: r)).trim(), 'bien escrito');
    expect(await changed(), {'d.txt'});
    final g = ChangeGroups()
      ..recordCommit('viejo', {
        'A': ['b.txt'],
      });
    g.amendCommit('viejo', 'nuevo', {
      'B': ['c.txt'],
      'A': ['b.txt'],
    });
    expect(g.commits, {
      'nuevo': {
        'A': ['b.txt'],
        'B': ['c.txt'],
      },
    });
  });

  test('gitignore: archivo raro, carpeta y extensión', () async {
    f('.gitignore').writeAsBytesSync([...'viejo\r\n# a'.codeUnits, 0xf1]); // CRLF, Latin-1 y sin salto final
    for (final p in ['logs/[a] ñ.log', 'logs/x/b.log', 'c.log', 'src/.env']) {
      f(p).writeAsStringSync('x');
    }
    final o = ignoreOptions(['logs/x/b.log']);
    expect(
      [o.files, o.folders, o.extension],
      [
        ['/logs/x/b.log'],
        ['/logs/x/', '/logs/'],
        '*.log',
      ],
    );
    expect(ignoreOptions(['src/.env']).extension, null);
    expect(ignoreOptions(['logs/[a] ñ.log', 'logs/x/b.log']).folders, ['/logs/']);
    await git(['add', 'logs/[a] ñ.log'], cwd: r); // en el stage: igual tiene que desaparecer
    await addToGitignore(r, ignoreOptions(['logs/[a] ñ.log']).files, ['logs/[a] ñ.log']);
    expect(await changed(), {'.gitignore', 'logs/x/b.log', 'c.log', 'src/.env'});
    await addToGitignore(r, ['*.log'], ['c.log']);
    await addToGitignore(r, ['*.log'], ['c.log']);
    expect(await changed(), {'.gitignore', 'src/.env'});
    expect(decodeGit(f('.gitignore').readAsBytesSync()).split('\r\n').length, 5); // 2 que había, 2 nuevas y el final
    expect(ignoreFolderPath(ignoreOptions(['a/[b]/c.x']).folders.first), 'a/[b]/');
  });
}
