import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'git.dart';

/// Grupos de cambios, como las changelists de JetBrains: repartir los cambios
/// de un repo por tarea ("Buscador", "Reportes"...) para commitear, apartar o
/// proteger por grupo en vez de archivo por archivo.
///
/// Un archivo va entero a un grupo, salvo que se repartan sus bloques: entonces
/// cada bloque va al suyo y el archivo aparece en los dos grupos. Los bloques se
/// reconocen por su contenido ([hunkKeys]), así siguen en su grupo aunque
/// cambien de línea. Lo nuevo que se toca cae en el grupo [active].
///
/// Se guarda en `<.git>/mickhub/grupos.json`: es local, nunca se sube, y Claude
/// Code lo puede editar (la app lo relee al refrescar).
class ChangeGroups {
  ChangeGroups({
    List<String>? names,
    this.active,
    Map<String, String>? files,
    Map<String, Map<String, String>>? hunks,
    Set<String>? collapsed,
    Map<String, String>? sessions,
    Map<String, Map<String, List<String>>>? commits,
    Map<String, Map<String, String>>? shelved,
    Set<String>? protectedGroups,
    Map<String, String>? descriptions,
  }) : names = names ?? [],
       files = files ?? {},
       hunks = hunks ?? {},
       collapsed = collapsed ?? {},
       sessions = sessions ?? {},
       commits = commits ?? {},
       shelved = shelved ?? {},
       protectedGroups = protectedGroups ?? {},
       descriptions = descriptions ?? {};

  /// Grupos en el orden en que se muestran.
  List<String> names;

  /// Grupo donde caen los archivos nuevos que se tocan (null = "Sin grupo").
  String? active;

  /// Ruta -> grupo del archivo entero ('' = sin grupo, puesto a propósito o
  /// porque ya estaba cuando no había grupo activo; así no se lo lleva el activo).
  Map<String, String> files;

  /// Ruta -> (clave de bloque -> grupo), solo para archivos repartidos. Un
  /// bloque sin entrada sigue al grupo del archivo.
  Map<String, Map<String, String>> hunks;

  /// Grupos contraídos en la lista ('' = "Sin grupo").
  Set<String> collapsed;

  /// Sesión de Claude Code -> su grupo (`bin/mickhub.dart`): lo que edita
  /// cada sesión cae solo en su grupo, así dos sesiones a la vez no se mezclan.
  Map<String, String> sessions;

  /// Hash de commit -> (grupo -> archivos suyos que entraron). El grupo "viaja"
  /// con el commit: el Historial muestra sus archivos agrupados aunque ya esté
  /// subido, y el grupo no se ve vacío mientras tenga commits sin subir. Se
  /// conserva aunque el grupo se borre.
  Map<String, Map<String, List<String>>> commits;

  /// Hash del commit de un apartado -> (ruta -> grupo que tenía al apartarla).
  /// Al recuperarlo, cada archivo vuelve a ese grupo aunque mientras tanto otra
  /// cosa lo haya reclamado (pasaba: caían en el grupo de la sesión de Claude).
  Map<String, Map<String, String>> shelved;

  /// Grupos protegidos enteros: lo que entre después (grupo activo, `mover`,
  /// lo que edita una sesión) se protege solo ([protectJoined]).
  Set<String> protectedGroups;

  /// Grupo -> de qué se trata. La pone sola la sesión de Claude que lo crea (su
  /// último pedido, después lo que ella misma escribe con `mickhub descripcion`)
  /// o el dueño desde la app. Se conserva aunque el grupo se vacíe, como
  /// [sessions], para que vuelva con el mismo nombre.
  Map<String, String> descriptions;

  /// Anota qué archivos de cada grupo entraron en [hash] ("Sin grupo" no se anota).
  // ponytail: solo los últimos 5000 commits; los más viejos pierden la etiqueta.
  void recordCommit(String hash, Map<String, Iterable<String>> byGroup) {
    final m = {
      for (final e in byGroup.entries)
        if (e.key.isNotEmpty) e.key: e.value.toSet().toList(),
    };
    if (m.isEmpty) return;
    commits[hash] = m;
    while (commits.length > 5000) {
      commits.remove(commits.keys.first);
    }
  }

  /// El commit [from] se corrigió y ahora es [to]: conserva sus grupos y suma los
  /// de lo que se agregó.
  void amendCommit(String from, String to, Map<String, List<String>> added) {
    final old = commits.remove(from) ?? const <String, List<String>>{};
    recordCommit(to, {
      for (final g in {...old.keys, ...added.keys}) g: [...?old[g], ...?added[g]],
    });
  }

  void _relabelCommits(String from, String to) {
    for (final m in commits.values) {
      final moved = m.remove(from);
      if (moved != null) m[to] = {...?m[to], ...moved}.toList();
    }
  }

  factory ChangeGroups.fromJson(Map<String, dynamic> j) => ChangeGroups(
    names: List<String>.from(j['groups'] ?? const []),
    active: j['active'],
    files: Map<String, String>.from(j['files'] ?? const {}),
    hunks: {for (final e in ((j['hunks'] ?? const {}) as Map).entries) e.key as String: Map<String, String>.from(e.value as Map)},
    collapsed: Set<String>.from(j['collapsed'] ?? const []),
    sessions: Map<String, String>.from(j['sessions'] ?? const {}),
    commits: {
      for (final e in ((j['commits'] ?? const {}) as Map).entries)
        e.key as String: e.value is List
            ? {for (final g in e.value as List) g as String: <String>[]} // formato del primer día: solo nombres
            : {for (final g in (e.value as Map).entries) g.key as String: List<String>.from(g.value as List)},
    },
    shelved: {
      for (final e in ((j['shelved'] ?? const {}) as Map).entries) e.key as String: Map<String, String>.from(e.value as Map),
    },
    protectedGroups: Set<String>.from(j['protectedGroups'] ?? const []),
    descriptions: Map<String, String>.from(j['descriptions'] ?? const {}),
  ).._extra = Map.of(j);

  /// Todo lo leído del JSON, también claves que esta versión no conoce: se
  /// vuelven a escribir para no borrarlas (una app vieja borraba `sessions` y
  /// `commits` de `mickhub` al guardar).
  Map<String, dynamic> _extra = {};

  Map<String, dynamic> toJson() => {
    ..._extra,
    'groups': names,
    'active': active,
    'files': files,
    'hunks': hunks,
    'collapsed': collapsed.toList(),
    'sessions': sessions,
    'commits': commits,
    'shelved': shelved,
    'protectedGroups': protectedGroups.toList(),
    'descriptions': descriptions,
  };

  /// Carpeta `<.git>/mickhub` del repo (grupos, candado y fotos de sesiones).
  static Future<Directory> dir(String repo) async =>
      Directory('${(await git(['rev-parse', '--absolute-git-dir'], cwd: repo)).trim()}/mickhub');

  static Future<File> _file(String repo) async => File('${(await dir(repo)).path}/grupos.json');

  /// Avisa cuando el JSON cambia en disco (Claude Code moviendo cambios).
  static Future<StreamSubscription<FileSystemEvent>> watch(String repo, void Function() onChange) async {
    final f = await _file(repo);
    await f.parent.create(recursive: true);
    return f.parent
        .watch()
        .where((e) => e.path == f.path || (e is FileSystemMoveEvent && e.destination == f.path))
        .listen((_) => onChange());
  }

  static Future<ChangeGroups> load(String repo) async {
    try {
      final f = await _file(repo);
      if (!f.existsSync()) return ChangeGroups();
      return ChangeGroups.fromJson(jsonDecode(await f.readAsString()) as Map<String, dynamic>);
    } catch (_) {
      return ChangeGroups(); // JSON roto o repo raro: se empieza sin grupos
    }
  }

  /// Corre [body] con el candado `grupos.lock` del repo: la app y cada
  /// `mickhub` (una sesión de Claude por proceso) escriben el mismo JSON.
  static Future<T> withLock<T>(String repo, Future<T> Function(Directory dir) body) async {
    final d = await dir(repo);
    await d.create(recursive: true);
    final lock = File('${d.path}/grupos.lock');
    for (var i = 0; ; i++) {
      try {
        lock.createSync(exclusive: true);
        break;
      } on FileSystemException {
        final stale = lock.existsSync() && DateTime.now().difference(lock.statSync().modified).inSeconds > 10;
        if (stale || i > 250) {
          try {
            lock.deleteSync(); // quedó de un proceso que murió
          } on FileSystemException {
            // otro lo borró primero
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    try {
      return await body(d);
    } finally {
      try {
        lock.deleteSync();
      } on FileSystemException {
        // ya no estaba
      }
    }
  }

  /// Lee lo último del disco, le aplica [change] y lo guarda si cambió, todo
  /// con el candado: así no se pisa lo que otro proceso escribió entre medio
  /// (pasaba: la app guardaba una lectura vieja encima de un hook de mickhub).
  static Future<ChangeGroups> update(String repo, FutureOr<void> Function(ChangeGroups g) change) => withLock(repo, (_) async {
    final g = await load(repo);
    final before = jsonEncode(g.toJson());
    await change(g);
    if (jsonEncode(g.toJson()) != before) await g.save(repo);
    return g;
  });

  /// Escribe atómico (temporal + rename), por si Claude Code lo lee a la vez.
  Future<void> save(String repo) async {
    final f = await _file(repo);
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(toJson()));
    await tmp.rename(f.path);
  }

  /// Grupo del archivo entero ('' = sin grupo).
  String groupOf(String path) => files[path] ?? '';

  /// Pone al día las asignaciones con los archivos que tienen cambios: los
  /// nuevos caen en el grupo activo (o quedan sin grupo). Lo asignado a un grupo,
  /// "Sin grupo" incluido, **se recuerda aunque ahora no tenga cambios**: al apartar o al cambiar de
  /// rama (GitHub Desktop aparta solo) los cambios se van y vuelven, y deben
  /// volver a su grupo. Se olvida con [forget], al commitear o descartar. Sin
  /// grupos no hace nada, para no escribir el JSON en repos donde no se usan.
  /// Devuelve true si algo cambió.
  // ponytail: si se commitea fuera de MickHub, el archivo vuelve a su grupo la
  // próxima vez que cambie (se mueve con un clic). Upgrade: guardar con la
  // asignación el hash del blob para saber si es el mismo cambio.
  bool sync(Iterable<String> changed) {
    if (names.isEmpty && files.isEmpty && hunks.isEmpty) return false;
    final now = changed.toSet();
    var dirty = false;
    final known = {...names, ''};
    if (active != null && !known.contains(active)) {
      active = null;
      dirty = true;
    }
    for (final p in files.keys.toList()) {
      if (!known.contains(files[p])) {
        files[p] = ''; // su grupo ya no existe
        dirty = true;
      }
    }
    for (final p in hunks.keys.toList()) {
      final before = hunks[p]!.length;
      hunks[p]!.removeWhere((_, g) => !known.contains(g));
      if (hunks[p]!.isEmpty) hunks.remove(p);
      if (hunks[p]?.length != before) dirty = true;
    }
    // Claves con otras mayúsculas que las de git (un `mickhub` viejo en Windows
    // las guardaba en minúsculas): el archivo salía en "Sin grupo" con su grupo
    // guardado en otra clave. Se pasan a la ruta de git; gana el grupo real sobre ''.
    final byLower = {for (final p in now) p.toLowerCase(): p};
    for (final k in files.keys.toList()) {
      final real = byLower[k.toLowerCase()];
      if (real == null || now.contains(k)) continue;
      final g = files.remove(k)!;
      if ((files[real] ?? '').isEmpty) files[real] = g;
      dirty = true;
    }
    for (final k in hunks.keys.toList()) {
      final real = byLower[k.toLowerCase()];
      if (real == null || now.contains(k)) continue;
      final m = hunks.remove(k)!;
      hunks[real] ??= m;
      dirty = true;
    }
    for (final p in now) {
      if (!files.containsKey(p)) {
        files[p] = active ?? '';
        dirty = true;
      }
    }
    return dirty;
  }

  /// Olvida lo que ya no tiene cambios: ni en el working tree ([changed]) ni
  /// guardado en un apartado ([kept], sus archivos, para que al recuperarlos
  /// vuelvan a su grupo; los de GitHub Desktop al cambiar de rama también son
  /// apartados). Así `files` no acumula rutas viejas (llegó a tener 47). Los
  /// registros de apartados que ya no existen ([liveShelves]) también se van.
  /// Devuelve true si algo cambió.
  bool prune(Iterable<String> changed, Iterable<String> kept, Iterable<String> liveShelves) {
    final keep = {...changed, ...kept};
    final live = liveShelves.toSet();
    final n = files.length + hunks.length + shelved.length;
    files.removeWhere((p, _) => !keep.contains(p));
    hunks.removeWhere((p, _) => !keep.contains(p));
    shelved.removeWhere((h, _) => !live.contains(h));
    return files.length + hunks.length + shelved.length != n;
  }

  /// Olvida el grupo de [paths]: se commitearon o descartaron, así que si
  /// vuelven a cambiar es otro cambio (va al grupo activo).
  void forget(Iterable<String> paths) {
    for (final p in paths) {
      files.remove(p);
      hunks.remove(p);
    }
  }

  /// Después de un commit de [groups]: olvida lo commiteado ([whole] enteros,
  /// los bloques de esos grupos en [partial]) y quita de la lista los grupos que
  /// quedaron sin cambios (pedido del dueño: no dejar grupos vacíos). Su
  /// etiqueta en [commits] y su sesión se conservan: si la sesión vuelve a
  /// editar, el grupo reaparece con el mismo nombre.
  /// [changed] son los archivos que siguen con cambios: un grupo al que solo
  /// le quedan archivos recordados sin cambios (p. ej. un pubspec.lock que se
  /// tocó y se restauró) cuenta como vacío.
  void committed(Iterable<String> groups, Iterable<String> whole, Iterable<String> partial, {required Iterable<String> changed}) {
    final live = changed.toSet();
    final gs = groups.where((g) => g.isNotEmpty).toSet();
    forget(whole);
    for (final p in partial) {
      final m = hunks[p];
      if (m == null) continue;
      m.removeWhere((_, g) => gs.contains(g));
      if (m.isEmpty) {
        hunks.remove(p);
      } else if (gs.contains(files[p])) {
        files[p] = m.values.first; // ponytail: lo que queda del archivo pasa al grupo de otro bloque
      }
    }
    for (final g in gs) {
      if (live.any((p) => groupOf(p) == g || (hunks[p]?.containsValue(g) ?? false))) continue;
      names.remove(g);
      if (active == g) active = null;
      collapsed.remove(g);
    }
  }

  /// Grupo de cada bloque de [diff] (de [path]), en orden.
  List<String> hunkGroups(String path, String diff) {
    final own = hunks[path] ?? const {};
    return [for (final k in hunkKeys(diff)) own[k] ?? groupOf(path)];
  }

  /// Mueve el archivo entero a [group] ('' = sin grupo) y deshace su reparto.
  void moveFile(String path, String group) {
    hunks.remove(path);
    files[path] = group;
  }

  /// Crea un grupo y lo deja activo. Los archivos que ya tienen cambios quedan
  /// donde estaban (los sin grupo, sin grupo); [take] se mueven al nuevo.
  void add(String name, Iterable<String> changed, {Iterable<String> take = const []}) {
    for (final p in changed) {
      files.putIfAbsent(p, () => '');
    }
    names = [...names, name];
    active = name;
    for (final p in take) {
      moveFile(p, name);
    }
  }

  /// Mueve algunos bloques de un archivo a [group]. Si al final todos sus
  /// bloques quedan en el mismo grupo, el archivo deja de estar repartido.
  void moveHunks(String path, String diff, Set<int> indices, String group) {
    final keys = hunkKeys(diff);
    final current = hunkGroups(path, diff);
    final next = [for (var i = 0; i < keys.length; i++) indices.contains(i) ? group : current[i]];
    if (next.toSet().length <= 1) return moveFile(path, next.isEmpty ? group : next.first);
    hunks[path] = {
      for (var i = 0; i < keys.length; i++)
        if (next[i] != groupOf(path)) keys[i]: next[i],
    };
  }

  void rename(String from, String to) {
    names = [for (final n in names) n == from ? to : n];
    if (active == from) active = to;
    sessions.updateAll((_, g) => g == from ? to : g);
    _relabelCommits(from, to);
    files.updateAll((_, g) => g == from ? to : g);
    for (final m in hunks.values) {
      m.updateAll((_, g) => g == from ? to : g);
    }
    if (collapsed.remove(from)) collapsed.add(to);
    if (protectedGroups.remove(from)) protectedGroups.add(to);
    if (descriptions.remove(from) case final d?) descriptions[to] = d;
  }

  /// Borra el grupo; sus cambios pasan a "Sin grupo" (no se toca ningún archivo).
  void remove(String group) {
    names.remove(group);
    if (active == group) active = null;
    files.updateAll((_, g) => g == group ? '' : g);
    for (final m in hunks.values) {
      m.removeWhere((_, g) => g == group);
    }
    hunks.removeWhere((_, m) => m.isEmpty);
    collapsed.remove(group);
    protectedGroups.remove(group);
    sessions.removeWhere((_, g) => g == group);
    descriptions.remove(group);
  }

  /// Pasa todo lo de [from] a [to] (que ya existe) y borra [from].
  void merge(String from, String to) {
    files.updateAll((_, g) => g == from ? to : g);
    for (final m in hunks.values) {
      m.updateAll((_, g) => g == from ? to : g);
    }
    sessions.updateAll((_, g) => g == from ? to : g);
    _relabelCommits(from, to);
    names.remove(from);
    if (active == from) active = to;
    collapsed.remove(from);
    if (protectedGroups.remove(from)) protectedGroups.add(to);
    if (descriptions.remove(from) case final d? when !descriptions.containsKey(to)) descriptions[to] = d;
  }

  /// Grupo de la sesión [id] de Claude Code; si no tiene, crea "Sesión xxxx".
  String sessionGroup(String id) {
    var g = sessions[id];
    if (g == null) {
      final base = 'Sesión ${id.length > 4 ? id.substring(0, 4) : id}';
      var name = base;
      for (var n = 2; names.contains(name); n++) {
        name = '$base ($n)';
      }
      g = sessions[id] = name;
    }
    if (!names.contains(g)) names = [...names, g];
    return g;
  }

  /// Después de que una sesión editó [path]: los bloques de [diff] que no
  /// estaban en [before] (las claves de antes de editar) son de [group]; los
  /// que ya estaban siguen en el suyo. Así, si el archivo tenía cambios de
  /// otra sesión o del dueño, no se los lleva. Devuelve true si algo cambió.
  bool claim(String path, String diff, Set<String> before, String group) {
    final keys = hunkKeys(diff);
    final old = hunkGroups(path, diff);
    final base = files[path] ?? active ?? '';
    final next = [
      for (var i = 0; i < keys.length; i++)
        if (hunks[path]?[keys[i]] != null) old[i] else if (before.contains(keys[i])) base else group,
    ];
    if (!next.contains(group)) return false; // la edición no dejó bloques nuevos
    final was = jsonEncode([files[path], hunks[path]]);
    if (next.toSet().length == 1) {
      moveFile(path, group);
    } else {
      files[path] = base;
      hunks[path] = {
        for (var i = 0; i < keys.length; i++)
          if (next[i] != base) keys[i]: next[i],
      };
    }
    return was != jsonEncode([files[path], hunks[path]]);
  }
}

/// Clave de cada bloque (`@@`) de un diff: un hash de sus líneas cambiadas, sin
/// números de línea ni contexto, para reconocerlo aunque se mueva en el archivo.
/// Dos bloques idénticos en el mismo archivo se distinguen por su orden.
List<String> hunkKeys(String diff) {
  final keys = <String>[];
  final seen = <String, int>{};
  StringBuffer? cur;
  void close() {
    if (cur == null) return;
    final h = sha1.convert(encodeGit(cur.toString())).toString().substring(0, 16);
    final n = seen[h] = (seen[h] ?? 0) + 1;
    keys.add(n == 1 ? h : '$h#$n');
  }

  for (final l in diff.split('\n')) {
    if (l.startsWith('@@')) {
      close();
      cur = StringBuffer();
    } else if (cur != null && (l.startsWith('+') || l.startsWith('-'))) {
      cur.writeln(l);
    }
  }
  close();
  return keys;
}

/// Aparta (ver [shelveParts]) y anota de qué grupo era cada archivo, para
/// devolverlo ahí al recuperarlo ([unshelveGrouped]). Lo usan la app y `mickhub`.
Future<void> shelveGrouped(String repo, String name, {required List<String> whole, Map<String, (String, Set<int>)> parts = const {}}) async {
  Future<String> top() async => (await git(['rev-parse', '-q', '--verify', 'refs/stash'], cwd: repo, okCodes: {0, 1})).trim();
  final before = await top();
  await shelveParts(repo, name, whole: whole, parts: parts);
  final hash = await top();
  if (hash.isEmpty || hash == before) return; // no había nada que apartar
  await ChangeGroups.update(repo, (g) {
    if (g.names.isEmpty && g.files.isEmpty) return; // repo sin grupos: no se escribe el JSON
    g.shelved[hash] = {for (final p in [...whole, ...parts.keys]) p: g.groupOf(p)};
  });
}

/// Recupera el apartado (ver [unshelve]) y devuelve cada archivo al grupo que
/// tenía al apartarlo. Los que ya tenían cambios antes de recuperar se quedan
/// donde estaban (esos cambios no son del apartado). Un grupo que se borró
/// mientras tanto se vuelve a crear.
Future<Restored> unshelveGrouped(String repo, Shelf s) async {
  final hash = await shelfHash(repo, s);
  final before = {for (final f in await status(repo)) f.path};
  final r = await unshelve(repo, s);
  await ChangeGroups.update(repo, (g) {
    final rec = g.shelved.remove(hash);
    if (rec == null) return;
    for (final MapEntry(key: path, value: group) in rec.entries) {
      if (before.contains(path)) continue;
      if (group.isNotEmpty && !g.names.contains(group)) g.names = [...g.names, group];
      g.files[path] = group;
    }
  });
  return r;
}

/// Deshace el último commit (ver [undoLastCommit]): sus archivos vuelven a los
/// grupos con que se commitearon. Devuelve su mensaje (título, descripción) para
/// ponerlo otra vez en el campo del commit, como GitHub Desktop; null si era un merge.
Future<(String, String)?> undoCommitGrouped(String repo) async {
  final hash = (await git(['rev-parse', 'HEAD'], cwd: repo)).trim();
  final message = (await git(['log', '-1', '--format=%B'], cwd: repo)).trim().split('\n');
  final merge = await isMergeCommit(repo, hash);
  final before = {for (final f in await status(repo)) f.path};
  await undoLastCommit(repo);
  final back = {for (final f in await status(repo)) f.path}.difference(before);
  await ChangeGroups.update(repo, (g) {
    for (final MapEntry(key: group, value: paths) in (g.commits.remove(hash) ?? const <String, List<String>>{}).entries) {
      final mine = paths.where(back.contains);
      if (mine.isEmpty) continue;
      if (!g.names.contains(group)) g.names = [...g.names, group];
      for (final p in mine) {
        g.moveFile(p, group);
      }
    }
  });
  return merge ? null : (message.first, message.skip(1).join('\n').trim());
}

/// Pone grupos.json al día con git: asigna lo nuevo al grupo activo
/// ([ChangeGroups.sync]) y olvida lo que ya no tiene cambios, ni está apartado
/// ni protegido ([ChangeGroups.prune]). La app y `mickhub` lo corren después de
/// commitear, apartar y recuperar, y `mickhub estado` antes de mostrar: así los
/// dos calculan lo mismo (antes el CLI mostraba en "Sin grupo" lo que la app
/// ponía en el grupo activo).
Future<ChangeGroups> reconcile(String repo) async {
  final (files, list, locked) = await (status(repo), shelves(repo), protectedFiles(repo)).wait;
  final changed = [for (final f in files) ...[f.path, ?f.oldPath]];
  final (inShelves, hashes) = await (
    Future.wait(list.map((s) => shelfFiles(repo, s))),
    Future.wait(list.map((s) => shelfHash(repo, s))),
  ).wait;
  final g = await ChangeGroups.update(repo, (g) {
    g.sync(files.map((f) => f.path));
    g.prune(changed, [...inShelves.expand((x) => x), ...locked.map((p) => p.path)], hashes);
  });
  await protectJoined(repo, g, files);
  return g;
}

/// Protege los archivos de [files] que están (enteros) en un grupo protegido.
/// Los repartidos con otro grupo no: no se puede proteger medio archivo.
/// Devuelve las rutas que protegió.
Future<List<String>> protectJoined(String repo, ChangeGroups g, List<FileChange> files) async {
  if (g.protectedGroups.isEmpty) return const [];
  final done = <String>[];
  for (final f in files) {
    if (g.hunks.containsKey(f.path) || !g.protectedGroups.contains(g.groupOf(f.path))) continue;
    await protect(repo, f);
    done.add(f.path);
  }
  return done;
}

/// Protege el grupo entero y lo marca para que lo que entre después también se
/// proteja. Devuelve (protegidos, repartidos que quedaron sin proteger).
Future<(List<String>, List<String>)> protectGroup(String repo, String group) async {
  final g = await ChangeGroups.update(repo, (g) => g.protectedGroups.add(group));
  final files = await status(repo);
  final split = [
    for (final f in files)
      if (g.hunks[f.path]?.containsValue(group) ?? false) f.path,
  ];
  return (await protectJoined(repo, g, files), split);
}

/// Quita la marca y desprotege todo lo del grupo: vuelve a Cambios en su grupo.
Future<List<String>> unprotectGroup(String repo, String group) async {
  final g = await ChangeGroups.update(repo, (g) => g.protectedGroups.remove(group));
  final done = <String>[];
  for (final p in await protectedFiles(repo)) {
    if (g.groupOf(p.path) != group) continue;
    await unprotect(repo, p);
    done.add(p.path);
  }
  return done;
}

/// Desprotege un archivo suelto. Si su grupo está protegido lo saca a "Sin
/// grupo": si se quedara, se volvería a proteger solo.
Future<void> unprotectFile(String repo, Protected p) async {
  await ChangeGroups.update(repo, (g) {
    if (g.protectedGroups.contains(g.groupOf(p.path))) g.files[p.path] = '';
  });
  await unprotect(repo, p);
}
