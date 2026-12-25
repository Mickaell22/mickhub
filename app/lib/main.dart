import 'dart:async';
import 'dart:math' show min;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'accounts.dart';
import 'accounts_ui.dart';
import 'avatar.dart';
import 'change_groups.dart';
import 'clone_dialog.dart';
import 'decor.dart';
import 'git.dart';
import 'panes.dart';
import 'personalize.dart';
import 'repo_dialogs.dart';
import 'settings.dart';
import 'summaries.dart';
import 'summaries_pane.dart';
import 'system.dart';
import 'theme.dart';
import 'updater.dart';
import 'welcome.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = Settings();
  await settings.load();
  avatarDir = Directory('${settings.dataDir.path}${Platform.pathSeparator}fotos');
  applyLook(settings); // la paleta antes del primer cuadro
  runApp(_App(settings: settings));
}

/// Raíz: al cambiar la paleta rehace el tema y reconstruye todo el árbol
/// (los colores de [Gh] cambian por debajo, ver `rebuildAll`).
class _App extends StatefulWidget {
  const _App({required this.settings});
  final Settings settings;

  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  @override
  void initState() {
    super.initState();
    lookState.addListener(_restyle);
  }

  @override
  void dispose() {
    lookState.removeListener(_restyle);
    super.dispose();
  }

  void _restyle() {
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) rebuildAll(context);
    });
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'MickHub',
    debugShowCheckedModeBanner: false,
    theme: ghTheme(),
    // Los avisos van a la derecha: a lo ancho tapaban el botón de commit.
    builder: (context, child) {
      final theme = Theme.of(context), left = min(440.0, MediaQuery.sizeOf(context).width * 0.4);
      return Theme(
        data: theme.copyWith(snackBarTheme: theme.snackBarTheme.copyWith(insetPadding: EdgeInsets.fromLTRB(left, 5, 16, 16))),
        child: child!,
      );
    },
    home: Shell(settings: widget.settings),
  );
}

enum Foldout { none, repos, branches }

enum RepoTab { changes, history, summaries }

/// Ventana principal con la disposición de GitHub Desktop: barra de 50 px con
/// repositorio, rama y sincronización; abajo la columna lateral y el diff.
class Shell extends StatefulWidget {
  const Shell({super.key, required this.settings});
  final Settings settings;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  Settings get s => widget.settings;

  List<String> _repos = [];
  final _remotes = <String, String>{}; // ruta -> remoteKey de origin
  final _origins = <String, String>{}; // ruta -> URL de origin
  final _sessions = <String, Session>{}; // id de cuenta -> estado de su sesión
  String? _repo;
  BranchState? _branch;
  Foldout _foldout = Foldout.none;
  RepoTab _tab = RepoTab.changes;
  String? _focusHash; // commit a abrir en el Historial (desde Resúmenes); se usa una vez
  int _tick = 0;
  bool _syncing = false;
  final _lastFetch = <String, DateTime>{};
  final _summaries = <String, RepoSummary>{}; // ruta -> rama, ↓↑ y cambios (lista y barra)
  Timer? _fetchTimer;
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<FileSystemEvent>? _settingsWatch;
  Release? _update; // versión nueva publicada, si hay
  (String, int?)? _editorFocus; // archivo y línea que se ven en Cambios, para abrirlos en el editor
  Timer? _updateTimer;
  Timer? _reloadDebounce;

  @override
  void initState() {
    super.initState();
    // Como Desktop: al volver a la ventana se refresca el estado del repo.
    // Al volver a la ventana: refrescar el repo y revisar si alguna sesión venció.
    _lifecycle = AppLifecycleListener(
      // Ventana oculta o minimizada: la decoración se detiene.
      onHide: () => decorClock.visible = false,
      onShow: () => decorClock.visible = true,
      onResume: () {
        _refresh();
        _checkSessions();
        final last = _lastFetch[_repo];
        if (_repo != null && (last == null || DateTime.now().difference(last) > const Duration(minutes: 2))) _fetchAll([_repo!]);
      },
    );
    FocusManager.instance.addLateKeyEventHandler(_lateKey);
    _checkSessions();
    s.trash.purge(Duration(days: s.trashDays)); // la papelera se vacía sola
    // Busca versiones nuevas al abrir y cada 6 h (solo en builds de release).
    _checkUpdate();
    _updateTimer = Timer.periodic(const Duration(hours: 6), (_) => _checkUpdate());
    // Como Desktop: fetch en segundo plano para saber si hay algo que traer.
    _fetchTimer = Timer.periodic(const Duration(minutes: 10), (_) => _fetchAll(_repos));
    // Si alguien edita el JSON de ajustes desde fuera (Claude Code clonando o
    // agrupando repos), se recarga la lista sin reiniciar la app.
    _settingsWatch = s.watch(() {
      _reloadDebounce?.cancel();
      _reloadDebounce = Timer(const Duration(milliseconds: 300), () async {
        await s.load();
        _restyle(); // load() no avisa a los oyentes: la paleta editada desde fuera
        if (mounted) await _loadRepos(reopen: false);
      });
    });
    if (!s.welcomed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        s.update((s) => s.welcomed = true);
        _showWelcome();
      });
    }
    _loadRepos();
    // La paleta sigue a los ajustes (Personalización o el JSON editado desde
    // fuera) y a la fecha (cambio de día, temporada que empieza).
    s.addListener(_restyle);
    _lookTimer = Timer.periodic(const Duration(minutes: 5), (_) => _restyle());
  }

  Timer? _lookTimer;

  void _restyle() => applyLook(s);

  @override
  void dispose() {
    FocusManager.instance.removeLateKeyEventHandler(_lateKey);
    s.removeListener(_restyle);
    _lookTimer?.cancel();
    _lifecycle.dispose();
    _settingsWatch?.cancel();
    _updateTimer?.cancel();
    _fetchTimer?.cancel();
    _reloadDebounce?.cancel();
    super.dispose();
  }

  Future<void> _loadRepos({bool reopen = true}) async {
    final repos = s.localRepos();
    setState(() => _repos = repos);
    // Remotos primero: de ellos dependen la cuenta del repo y el botón de publicar.
    final urls = await Future.wait(repos.map(originUrl));
    _remotes.clear();
    _origins.clear();
    for (var i = 0; i < repos.length; i++) {
      if (urls[i] != null) {
        _remotes[repos[i]] = remoteKey(urls[i]!);
        _origins[repos[i]] = urls[i]!;
      }
    }
    final current = repos.contains(s.currentRepo) ? s.currentRepo : (repos.isEmpty ? null : repos.first);
    if (current != null && (reopen || current != _repo)) await _open(current);
    await _eachLimited(repos, 6, _loadSummary);
    if (reopen) await _fetchAll(repos);
  }

  /// Corre [f] sobre [items] con a lo sumo [n] a la vez (git en paralelo sin
  /// lanzar cien procesos juntos). Los errores de uno no frenan al resto.
  static Future<void> _eachLimited(List<String> items, int n, Future<void> Function(String) f) async {
    final it = items.iterator;
    Future<void> worker() async {
      while (it.moveNext()) {
        final x = it.current;
        try {
          await f(x);
        } catch (_) {}
      }
    }

    await Future.wait([for (var i = 0; i < n; i++) worker()]);
  }

  Future<void> _loadSummary(String repo) async {
    if (!Directory(repo).existsSync()) return;
    final sum = await repoSummary(repo);
    if (!mounted) return;
    setState(() {
      _summaries[repo] = sum;
      if (repo == _repo) _branch = sum.branch;
    });
  }

  /// Fetch callado de los repos con remoto; al terminar cada uno se actualizan
  /// sus ↓↑. Se salta el repo abierto si se está sincronizando.
  Future<void> _fetchAll(List<String> repos) => _eachLimited(
    [
      for (final r in repos)
        if (_origins[r] != null) r,
    ],
    3,
    (r) async {
      if (_syncing && r == _repo) return;
      await backgroundFetch(r, env: await gitAuthEnv(accountFor(_origins[r], s.accounts, overrideId: s.repoAccounts[r]), _origins[r]));
      _lastFetch[r] = DateTime.now();
      await _loadSummary(r);
    },
  );

  Future<void> _open(String repo) async {
    _editorFocus = null;
    setState(() {
      _repo = repo;
      _branch = _summaries[repo]?.branch; // lo último conocido, para no mostrar la barra vacía
      _foldout = Foldout.none;
    });
    if (s.currentRepo != repo) await s.update((x) => x.currentRepo = repo);
    await _refresh();
  }

  Future<void> _refresh() async {
    final repo = _repo;
    if (repo == null || !Directory(repo).existsSync()) return;
    try {
      final sum = await repoSummary(repo);
      if (mounted) {
        setState(() {
          _summaries[repo] = sum;
          if (repo == _repo) _branch = sum.branch;
        });
      }
    } on GitException catch (e) {
      _snack(e.message);
    }
    if (mounted) setState(() => _tick++);
  }

  void _snack(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _clone() async {
    setState(() => _foldout = Foldout.none);
    final path = await showCloneDialog(context, s, _remotes.values.toSet());
    if (path == null) return;
    if (s.reposDir == null || !path.startsWith(s.reposDir!)) await s.update((x) => x.extraRepos = [...x.extraRepos, path]);
    await _loadRepos();
    await _open(path);
  }

  Future<void> _newRepo() async {
    setState(() => _foldout = Foldout.none);
    try {
      final path = await showNewRepoDialog(context, s);
      if (path == null) return;
      final inReposDir =
          s.reposDir != null && File(path).parent.path == Directory(s.reposDir!).absolute.path.replaceFirst(RegExp(r'[\\/]$'), '');
      if (!inReposDir) await s.update((x) => x.extraRepos = [...x.extraRepos, path]);
      await _loadRepos();
      await _open(path);
    } catch (e) {
      _snack(e is GitException ? e.message : '$e');
    }
  }

  Future<void> _publish() async {
    final repo = _repo!;
    final url = await showPublishDialog(context, s, repo);
    if (url == null) return;
    _origins[repo] = url;
    _remotes[repo] = remoteKey(url);
    _snack('Publicado en $url');
    await _refresh();
  }

  Future<void> _addLocal() async {
    setState(() => _foldout = Foldout.none);
    final path = await pickFolder(initial: s.reposDir, confirm: 'Agregar');
    if (path == null) return;
    try {
      final root = (await git(['rev-parse', '--show-toplevel'], cwd: path)).trim();
      if (!s.extraRepos.contains(root) && !s.localRepos().contains(root)) {
        await s.update((x) => x.extraRepos = [...x.extraRepos, root]);
      }
      await _loadRepos();
      await _open(root);
    } catch (_) {
      _snack('Esa carpeta no es un repositorio de git. Para crear uno nuevo usa "Nuevo repositorio".');
    }
  }

  /// Pregunta si apartar los cambios sin commitear para poder traer.
  Future<bool> _askAutostash(List<String> files) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.inventory_2_outlined, size: 18),
              SizedBox(width: 8),
              Text('Tienes cambios en archivos que también llegan', style: TextStyle(fontSize: 14)),
            ],
          ),
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Git no trae para no pisar tus cambios sin commitear. MickHub puede apartarlos, traer y volver a '
                  'ponerlos encima. Si tocaste las mismas líneas que llegaron, te muestra el conflicto para que elijas; '
                  'tu copia queda guardada en Apartados hasta que termines.',
                ),
                if (files.isNotEmpty) ...[
                  const SizedBox(height: Gh.sp),
                  for (final f in files)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        f,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: Gh.fontSizeSm),
                      ),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Apartar, traer y volver a ponerlos')),
          ],
        ),
      ) ??
      false;

  /// Sincroniza como Desktop: publica, sube, trae o hace fetch según toque.
  /// [only] fuerza una acción ('fetch', 'pull' o 'push'), desde el clic derecho.
  Future<void> _sync({String? only}) async {
    final repo = _repo, b = _branch;
    if (repo == null || b == null) return;
    setState(() => _syncing = true);
    try {
      final env = await gitAuthEnv(_account, _origins[repo]); // la cuenta de GitHub del repo, no la activa en gh
      if (only == 'fetch') {
        await git(['fetch', '--prune'], cwd: repo, env: env);
        _lastFetch[repo] = DateTime.now();
      } else if (only == 'pull') {
        await pull(repo, identity: _account?.identityArgs ?? const [], env: env);
      } else if (only == 'push') {
        await git(
          [
            'push',
            if (b.upstream == null) ...['-u', 'origin', 'HEAD'],
          ],
          cwd: repo,
          env: env,
        );
        petCheer.value++;
      } else if (_origins[repo] == null) {
        if (mounted) setState(() => _syncing = false);
        await _publish();
        return;
      } else if (b.upstream == null) {
        await git(['push', '-u', 'origin', 'HEAD'], cwd: repo, env: env);
      } else if (b.behind > 0) {
        await pull(repo, identity: _account?.identityArgs ?? const [], env: env); // un pull puede crear un merge
      } else if (b.ahead > 0) {
        await git(['push'], cwd: repo, env: env);
        petCheer.value++;
      } else {
        await git(['fetch', '--prune'], cwd: repo, env: env);
        _lastFetch[repo] = DateTime.now();
      }
    } on GitException catch (e) {
      final locked = await protectedFiles(repo);
      final hit = locked.where((p) => e.message.contains(p.path)).map((p) => p.path).toList();
      final account = _account;
      if (hit.isNotEmpty) {
        await _protectedConflict(hit);
      } else if (e.message.contains('CONFLICT') || e.message.contains('Automatic merge failed')) {
        setState(() => _tab = RepoTab.changes);
        _snack('El pull trajo conflictos. Resuélvelos en Cambios (aviso naranja arriba) o aborta el merge.');
      } else if (pullBlockedBy(e.message) case final blocking? when mounted) {
        // Cambios sin commitear en archivos que también trae el pull: como
        // Desktop, se apartan, se trae y se vuelven a poner.
        if (await _askAutostash(blocking)) {
          try {
            await pull(repo, identity: account?.identityArgs ?? const [], env: await gitAuthEnv(account, _origins[repo]), autostash: true);
            if (await mergeState(repo) == MergeState.stash) {
              setState(() => _tab = RepoTab.changes);
              _snack('Se trajeron los cambios, pero chocaron con los tuyos en las mismas líneas. Resuélvelo en Cambios.');
            }
          } on GitException catch (e2) {
            _snack(e2.friendly);
          }
        }
      } else if (isAuthError(e.message) && account != null && mounted) {
        // Típico de Azure: la sesión vence cada cierto tiempo. Login y reintento.
        if (await askLogin(context, account, targetOf(_origins[repo]))) {
          _sessions[account.id] = const Session(SessionState.ok);
          if (mounted) setState(() => _syncing = false);
          return _sync(only: only);
        }
      } else {
        _snack(e.friendly);
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
      await _refresh();
    }
  }

  Future<void> _checkUpdate() async {
    final r = await checkForUpdate();
    if (mounted && r != null) setState(() => _update = r);
  }

  Future<void> _showUpdate() async {
    final r = _update!;
    final releasePage = 'https://github.com/$releaseRepo/releases/tag/${r.tag}';
    var busy = false;
    String? error;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.system_update_alt, size: 18, color: Gh.added),
              const SizedBox(width: 8),
              Text('MickHub ${r.tag} disponible', style: const TextStyle(fontSize: 14)),
            ],
          ),
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Tienes la $appVersion.', style: TextStyle(color: Gh.textSecondary)),
                const SizedBox(height: Gh.sp),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 260),
                  child: SingleChildScrollView(child: SelectableText(r.notes.isEmpty ? 'Sin notas.' : r.notes)),
                ),
                if (error != null) ...[const SizedBox(height: Gh.sp), Text(error!, style: const TextStyle(color: Gh.deleted))],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: busy ? null : () => Navigator.pop(c), child: const Text('Más tarde')),
            TextButton(onPressed: () => openUrl(releasePage), child: const Text('Ver en GitHub')),
            FilledButton.icon(
              icon: busy
                  ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.download, size: 16),
              label: Text(busy ? 'Descargando…' : 'Actualizar y reiniciar'),
              onPressed: busy
                  ? null
                  : () async {
                      if (!canWriteInstallDir()) {
                        setD(() => error = 'No puedo escribir en ${installDir.path}. Descárgala desde GitHub y reemplaza la carpeta.');
                        return;
                      }
                      setD(() {
                        busy = true;
                        error = null;
                      });
                      try {
                        await downloadAndApply(r);
                        exit(0); // el script de actualización espera este cierre
                      } catch (e) {
                        setD(() {
                          busy = false;
                          error = '$e';
                        });
                      }
                    },
            ),
          ],
        ),
      ),
    );
  }

  /// Cuenta del repo abierto: la forzada a mano o la que calza con su remoto.
  Account? get _account => _repo == null ? null : accountFor(_origins[_repo], s.accounts, overrideId: s.repoAccounts[_repo]);

  Future<void> _checkSessions() async {
    final results = await Future.wait(s.accounts.map(checkSession));
    if (!mounted) return;
    setState(() {
      for (var i = 0; i < s.accounts.length && i < results.length; i++) {
        _sessions[s.accounts[i].id] = results[i];
      }
    });
  }

  bool get _sessionProblem => s.accounts.any((a) => _sessions[a.id] != null && _sessions[a.id]!.state != SessionState.ok);

  /// El remoto cambió un archivo que el usuario tiene protegido: git no puede
  /// traerlo sin pisar su versión local, así que se explica qué hacer.
  Future<void> _protectedConflict(List<String> paths) => showDialog(
    context: context,
    builder: (c) => AlertDialog(
      backgroundColor: Gh.bg,
      title: const Text('El remoto cambió archivos protegidos', style: TextStyle(fontSize: 14)),
      content: SizedBox(
        width: 460,
        child: Text(
          'No se pudo traer los cambios porque el remoto modificó archivos que tienes protegidos:\n\n'
          '${paths.map((p) => '  • $p').join('\n')}\n\n'
          'Para seguir: desprotégelos en la sección "Protegidos" de Cambios, guarda tu versión '
          '(cópiala o usa stash), vuelve a hacer pull y protégelos otra vez.',
        ),
      ),
      actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('Entendido'))],
    ),
  );

  Future<void> _switchBranch(String name, {bool remote = false}) async {
    setState(() => _foldout = Foldout.none);
    try {
      // Una remota crea la local que la sigue, con el mismo nombre.
      await git(remote ? ['switch', '--track', name] : ['switch', name], cwd: _repo);
    } on GitException catch (e) {
      final blocking = pullBlockedBy(e.message);
      if (blocking == null) {
        _snack(e.friendly);
      } else if (mounted) {
        await _switchShelving(name, blocking, remote: remote);
      }
    }
    await _refresh();
  }

  /// Los cambios sin commitear chocan con la otra rama: como Desktop, ofrece
  /// dejarlos guardados en la de ahora y cambiar.
  Future<void> _switchShelving(String name, List<String> blocking, {required bool remote}) async {
    final repo = _repo!, from = _branch?.name ?? '';
    final locked = {for (final p in await protectedFiles(repo)) p.path};
    if (blocking.any(locked.contains)) {
      return _snack(
        'La otra rama trae otra versión de archivos que tienes protegidos: ${blocking.where(locked.contains).join(', ')}. Desprotégelos para cambiar.',
      );
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Tus cambios chocan con esa rama', style: TextStyle(fontSize: 14)),
        content: SizedBox(
          width: 460,
          child: Text(
            '"$name" tiene otra versión de archivos que cambiaste sin commitear:\n\n'
            '${blocking.map((p) => '  • $p').join('\n')}\n\n'
            'MickHub puede apartar todos tus cambios de "$from" y cambiar. Quedan en Apartados para recuperarlos cuando vuelvas.',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Apartar y cambiar')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await shelveGrouped(
        repo,
        'Cambios de $from',
        whole: [
          for (final f in await status(repo)) ...[f.path, ?f.oldPath],
        ],
      );
      await git(remote ? ['switch', '--track', name] : ['switch', name], cwd: repo);
      _snack('Tus cambios quedaron en Apartados como "Cambios de $from".');
    } on GitException catch (e) {
      _snack(e.friendly);
    }
  }

  /// Atajos de teclado (los de GitHub Desktop donde hay uno equivalente).
  /// Ctrl+Enter para hacer commit vive en la caja de commit.
  static const shortcutHelp = [
    ('Ctrl+T', 'Elegir repositorio'),
    ('Ctrl+B', 'Elegir rama'),
    ('Ctrl+Shift+N', 'Nueva rama local'),
    ('Ctrl+1 / Ctrl+2 / Ctrl+3', 'Ir a Cambios / Historial / Resúmenes'),
    ('Ctrl+Shift+P', 'Fetch, pull o push (lo que diga el botón)'),
    ('Ctrl+Shift+F', 'Abrir la carpeta del repo'),
    ('Ctrl+Shift+A', 'Abrir el repo en el editor'),
    ('Ctrl+`', 'Abrir el repo en la terminal'),
    ('Ctrl+Shift+G', 'Ver el repo en GitHub (o Azure DevOps)'),
    ('Ctrl+Alt+B', 'Ver la rama en GitHub (o Azure DevOps)'),
    ('Ctrl+Enter', 'Hacer commit'),
    ('F5', 'Refrescar'),
    ('Esc', 'Cerrar el desplegable, o volver a la vista vacía (soltar el archivo o commit abierto)'),
    ('Ctrl+/', 'Ver estos atajos'),
  ];

  Map<ShortcutActivator, VoidCallback> get _shortcuts {
    void toggle(Foldout f) => setState(() => _foldout = _foldout == f ? Foldout.none : f);
    final repo = _repo;
    return {
      const SingleActivator(LogicalKeyboardKey.keyT, control: true): () => toggle(Foldout.repos),
      if (repo != null) ...{
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): () => toggle(Foldout.branches),
        const SingleActivator(LogicalKeyboardKey.keyN, control: true, shift: true): _newBranch,
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): () => setState(() => _tab = RepoTab.changes),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true): () => setState(() => _tab = RepoTab.history),
        const SingleActivator(LogicalKeyboardKey.digit3, control: true): () => setState(() => _tab = RepoTab.summaries),
        const SingleActivator(LogicalKeyboardKey.comma, control: true): () => showPersonalize(context, s),
        const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true): () => _syncing ? null : _sync(),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true, shift: true): () => _openFolder(repo),
        const SingleActivator(LogicalKeyboardKey.keyA, control: true, shift: true): () => _openEditor(repo),
        const SingleActivator(LogicalKeyboardKey.backquote, control: true): () => _openTerminal(repo),
        const SingleActivator(LogicalKeyboardKey.keyG, control: true, shift: true): () => _openWeb(repoWebUrl(_origins[repo])),
        const SingleActivator(LogicalKeyboardKey.keyB, control: true, alt: true): _openBranchWeb,
        const SingleActivator(LogicalKeyboardKey.f5): _refresh,
      },
      // Esc: cierra el desplegable; sin desplegable, el panel suelta lo elegido.
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          _foldout == Foldout.none ? escapeTick.value++ : setState(() => _foldout = Foldout.none),
      const SingleActivator(LogicalKeyboardKey.slash, control: true): _showShortcuts,
    };
  }

  /// Los atajos también sin nada enfocado. Al desaparecer lo que tenía el foco (el
  /// filtro de un desplegable, un botón que se deshabilita) las teclas ya no pasan
  /// por [CallbackShortcuts] y todos los atajos morían hasta hacer clic en un
  /// campo. Aquí solo llega lo que nadie atendió; con un diálogo o menú abierto, nada.
  KeyEventResult _lateKey(KeyEvent e) {
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return KeyEventResult.ignored;
    for (final MapEntry(key: activator, value: run) in _shortcuts.entries) {
      if (!activator.accepts(e, HardwareKeyboard.instance)) continue;
      run();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _showWelcome() =>
      showWelcome(context, s, onAccounts: () => showAccountsDialog(context, s, _sessions, () => setState(() {})), onClone: _clone);

  void _showShortcuts() => showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.keyboard_outlined, size: 18),
          SizedBox(width: 8),
          Text('Atajos de teclado', style: TextStyle(fontSize: 14)),
        ],
      ),
      scrollable: true,
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (keys, what) in shortcutHelp)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    Container(
                      width: 130,
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Gh.box,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Gh.border),
                      ),
                      child: Text(keys, style: Gh.mono.copyWith(fontSize: Gh.fontSizeSm, height: 1.2)),
                    ),
                    const SizedBox(width: Gh.sp),
                    Expanded(child: Text(what)),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        Text(
          'MickHub ${appVersion.isEmpty ? '(compilación local)' : appVersion}',
          style: TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary),
        ),
        FilledButton(onPressed: () => Navigator.pop(c), child: const Text('Cerrar')),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: _shortcuts,
      child: Focus(autofocus: true, child: _scaffold()),
    );
  }

  Widget _scaffold() {
    return Scaffold(
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(),
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(child: _body()),
                if (_foldout != Foldout.none) ...[
                  Positioned.fill(
                    child: GestureDetector(
                      onTap: () => setState(() => _foldout = Foldout.none),
                      child: Container(color: Colors.black38),
                    ),
                  ),
                  Positioned(
                    left: _foldout == Foldout.repos ? 0 : s.sidebarWidth,
                    top: 0,
                    bottom: 0,
                    width: 365,
                    child: Material(color: Gh.bg, elevation: 8, child: _foldout == Foldout.repos ? _repoList() : _branchList()),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbar() {
    final b = _branch;
    final noRemote = _repo != null && b != null && _origins[_repo] == null;
    final (syncTitle, syncLabel, syncIcon) = switch (b) {
      null => ('', 'Fetch origin', Icons.sync),
      _ when noRemote => ('Crearlo en GitHub o Azure y subirlo', 'Publicar repositorio', Icons.cloud_upload_outlined),
      BranchState(upstream: null) => ('Subir esta rama al remoto', 'Publicar rama', Icons.cloud_upload_outlined),
      BranchState(behind: > 0) => (
        b.behind == 1 ? '1 commit para traer' : '${b.behind} commits para traer',
        'Pull origin',
        Icons.arrow_downward,
      ),
      BranchState(ahead: > 0) => (
        b.ahead == 1 ? '1 commit para subir' : '${b.ahead} commits para subir',
        'Push origin',
        Icons.arrow_upward,
      ),
      _ => (
        _lastFetch[_repo] == null ? 'Sin fetch en esta sesión' : 'Último fetch ${timeAgo(_lastFetch[_repo]!)}',
        'Fetch origin',
        Icons.sync,
      ),
    };
    final icons = <Widget>[
      if (_update != null)
        Padding(
          padding: const EdgeInsets.only(right: 6),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Gh.added, visualDensity: VisualDensity.compact),
            onPressed: _showUpdate,
            icon: const Icon(Icons.system_update_alt, size: 16),
            label: Text('Actualizar a ${_update!.tag}'),
          ),
        ),
      IconButton(
        tooltip: 'Personalización (Ctrl+,)',
        iconSize: 18,
        onPressed: () => showPersonalize(context, s),
        icon: const Icon(Icons.palette_outlined),
      ),
      IconButton(tooltip: 'Bienvenida y consejos', iconSize: 18, onPressed: _showWelcome, icon: const Icon(Icons.help_outline)),
      IconButton(tooltip: 'Atajos de teclado (Ctrl+/)', iconSize: 18, onPressed: _showShortcuts, icon: const Icon(Icons.keyboard_outlined)),
      IconButton(
        tooltip: _sessionProblem ? 'Cuentas: hay una sesión vencida' : 'Cuentas',
        iconSize: 18,
        onPressed: () => showAccountsDialog(context, s, _sessions, () => setState(() {})),
        icon: Badge(
          isLabelVisible: _sessionProblem,
          backgroundColor: Gh.deleted,
          smallSize: 8,
          child: const Icon(Icons.manage_accounts_outlined),
        ),
      ),
      if (_repo != null) ...[
        IconButton(
          tooltip: 'Abrir carpeta',
          iconSize: 18,
          onPressed: () => _openFolder(_repo!),
          icon: const Icon(Icons.folder_open_outlined),
        ),
        IconButton(tooltip: 'Abrir en el editor', iconSize: 18, onPressed: () => _openEditor(_repo!), icon: const Icon(Icons.code)),
        IconButton(tooltip: 'Abrir en la terminal', iconSize: 18, onPressed: () => _openTerminal(_repo!), icon: const Icon(Icons.terminal)),
        if (webName(_origins[_repo]) case final web?)
          IconButton(
            tooltip: 'Ver en $web (Ctrl+Shift+G)',
            iconSize: 18,
            onPressed: () => _openWeb(repoWebUrl(_origins[_repo])),
            icon: const Icon(Icons.open_in_new),
          ),
        IconButton(tooltip: 'Papelera', iconSize: 18, onPressed: _showTrash, icon: const Icon(Icons.delete_outline)),
        const SizedBox(width: Gh.sp / 2),
      ],
    ];
    // Rama y sincronizar ceden lugar a los íconos cuando la ventana es angosta.
    final side = ((MediaQuery.sizeOf(context).width - s.sidebarWidth - 330) / 2).clamp(130.0, 230.0);
    return Container(
      height: Gh.toolbarHeight,
      decoration: BoxDecoration(
        color: Gh.box,
        border: Border(bottom: Gh.divider),
      ),
      child: Row(
        children: [
          ToolbarButton(
            width: s.sidebarWidth,
            icon: Icons.book_outlined,
            title: 'Repositorio actual',
            label: _repo == null ? 'Ninguno' : repoName(_repo!),
            open: _foldout == Foldout.repos,
            dropdown: true,
            onTap: () => setState(() => _foldout = _foldout == Foldout.repos ? Foldout.none : Foldout.repos),
            onSecondary: _repo == null ? (at) => _addMenuAt(at) : (at) => _repoMenu(_repo!, at),
          ),
          ToolbarButton(
            width: side,
            icon: Icons.call_split,
            title: 'Rama actual',
            label: b?.name ?? '—',
            open: _foldout == Foldout.branches,
            dropdown: true,
            onTap: _repo == null ? null : () => setState(() => _foldout = _foldout == Foldout.branches ? Foldout.none : Foldout.branches),
            onSecondary: _repo == null || b == null ? null : (at) => _branchMenu(at),
          ),
          ToolbarButton(
            width: side,
            icon: syncIcon,
            title: syncTitle,
            label: _syncing ? 'Sincronizando…' : syncLabel,
            spinning: _syncing,
            onTap: _repo == null || b == null || _syncing ? null : _sync,
            onSecondary: _repo == null || b == null || _syncing ? null : _syncMenu,
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (_, box) => Row(
                children: [
                  // El hueco libre de la barra: escena en tira y la mascota.
                  const Expanded(child: ToolbarDecor()),
                  // En una ventana angosta los íconos se deslizan en vez de cortarse.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: box.maxWidth),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: icons),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openFolder(String path) async {
    try {
      await openFolder(path);
    } catch (e) {
      _snack('No se pudo abrir la carpeta: $e');
    }
  }

  /// Abre una página del repo en el navegador; [url] null = el repo no tiene
  /// remoto o no es de GitHub ni de Azure.
  Future<void> _openWeb(String? url) async {
    if (url == null) return _snack('Este repo no está en GitHub ni en Azure DevOps.');
    try {
      await openUrl(url);
    } catch (e) {
      _snack('No se pudo abrir el navegador: $e');
    }
  }

  Future<void> _openBranchWeb() async {
    final branch = _branch?.remoteName;
    if (branch == null) return _snack('Esta rama todavía no está publicada.');
    await _openWeb(branchWebUrl(_origins[_repo], branch));
  }

  Future<void> _openTerminal(String path) async {
    final t = await findTerminal(s.terminalCommand);
    if (t == null) {
      return _snack('No encontré una terminal. Pon su comando en "terminalCommand" de los ajustes.');
    }
    try {
      await openTerminal(t, path);
    } catch (_) {
      _snack('No se pudo abrir la terminal "$t". ¿Está instalada y en el PATH?');
    }
  }

  /// Retoma la sesión de Claude Code que maneja un grupo de cambios.
  Future<void> _openClaudeSession(String id) async {
    final dir = await claudeSessionDir(id);
    if (dir == null) return _snack('Esa sesión de Claude no está en este equipo (se hizo en otro o ya se borró).');
    final t = await findTerminal(s.terminalCommand);
    if (t == null) return _snack('No encontré una terminal. Pon su comando en "terminalCommand" de los ajustes.');
    try {
      await openClaudeSession(t, dir, id);
    } catch (e) {
      _snack('No se pudo abrir la sesión en "$t": $e');
    }
  }

  /// Abre el repo en el editor y, si estoy mirando un archivo en Cambios,
  /// también ese archivo en la primera línea que cambió.
  Future<void> _openEditor(String path) async {
    final focus = path == _repo && _tab == RepoTab.changes ? _editorFocus : null;
    try {
      await openInEditor(s.editorCommand, path, file: focus?.$1, line: focus?.$2);
    } catch (_) {
      _snack('No se encontró el editor "${s.editorCommand}". ¿Está instalado y en el PATH?');
    }
  }

  Future<void> _repoMenu(String repo, Offset at) async {
    final group = s.groups[repo];
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        menuItem('folder', Icons.folder_open_outlined, 'Abrir carpeta'),
        menuItem('editor', Icons.code, 'Abrir en el editor'),
        menuItem('terminal', Icons.terminal, 'Abrir en la terminal'),
        if (webName(_origins[repo]) case final web?) menuItem('web', Icons.open_in_new, 'Ver en $web'),
        menuItem('copy', Icons.content_copy, 'Copiar ruta'),
        const PopupMenuDivider(),
        menuItem('group', Icons.drive_file_move_outlined, 'Mover a grupo…'),
        if (s.accounts.isNotEmpty) menuItem('account', Icons.badge_outlined, 'Cuenta de este repo…'),
        if (group != null) menuItem('ungroup', Icons.folder_off_outlined, 'Quitar del grupo "$group"'),
        if (s.extraRepos.contains(repo)) ...[
          const PopupMenuDivider(),
          menuItem('remove', Icons.playlist_remove, 'Quitar de la lista', danger: true),
        ],
      ],
    );
    switch (action) {
      case 'folder':
        await _openFolder(repo);
      case 'editor':
        await _openEditor(repo);
      case 'terminal':
        await _openTerminal(repo);
      case 'web':
        await _openWeb(repoWebUrl(_origins[repo]));
      case 'copy':
        await Clipboard.setData(ClipboardData(text: repo));
      case 'account':
        if (!mounted) return;
        final id = await pickAccount(context, s.accounts, s.repoAccounts[repo]);
        if (id != null) {
          await s.update((x) => x.repoAccounts = id.isEmpty ? ({...x.repoAccounts}..remove(repo)) : {...x.repoAccounts, repo: id});
          setState(() {});
        }
      case 'group':
        final name = await _askGroup(group);
        if (name != null) await s.update((x) => x.groups = {...x.groups, repo: name});
        setState(() {});
      case 'ungroup':
        await s.update((x) => x.groups = {...x.groups}..remove(repo));
        setState(() {});
      case 'remove':
        await s.update((x) => x.extraRepos = [...x.extraRepos]..remove(repo));
        await _loadRepos();
    }
  }

  /// Pide un grupo: uno existente con un clic, o crea uno nuevo.
  Future<String?> _askGroup(String? current) async {
    final existing = s.allGroups();
    final choice = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: Gh.bg,
        title: const Text('Mover a grupo', style: TextStyle(fontSize: 14)),
        content: SizedBox(
          width: 380,
          child: existing.isEmpty
              ? Text('Todavía no hay grupos. Crea el primero.', style: TextStyle(color: Gh.textSecondary))
              : Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final g in existing)
                      ChoiceChip(
                        avatar: Icon(groupIcon(s.groupIcons[g]), size: 16),
                        label: Text(g),
                        selected: g == current,
                        onSelected: (_) => Navigator.pop(c, g),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
          FilledButton.icon(
            onPressed: () => Navigator.pop(c, '\u0000nuevo'),
            icon: const Icon(Icons.add, size: 16),
            label: const Text('Nuevo grupo…'),
          ),
        ],
      ),
    );
    if (choice != '\u0000nuevo') return choice;
    final created = await _editGroup();
    return created;
  }

  /// Crea un grupo, o edita [name] si se da: nombre, ícono y qué repos tiene.
  /// Devuelve el nombre final del grupo.
  Future<String?> _editGroup([String? name]) async {
    final ctrl = TextEditingController(text: name);
    var icon = s.groupIcons[name] ?? 'carpeta';
    var query = '';
    final members = {
      for (final e in s.groups.entries)
        if (e.value == name) e.key,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          backgroundColor: Gh.bg,
          title: Text(name == null ? 'Nuevo grupo' : 'Editar grupo', style: const TextStyle(fontSize: 14)),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  decoration: InputDecoration(hintText: 'Nombre (p. ej. Trabajo)', prefixIcon: Icon(groupIcon(icon), size: 18)),
                ),
                const SizedBox(height: Gh.sp),
                const Text('Ícono', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final e in groupIcons.entries)
                      IconButton(
                        tooltip: e.key,
                        isSelected: e.key == icon,
                        style: IconButton.styleFrom(
                          backgroundColor: e.key == icon ? Gh.blue : Gh.hover,
                          foregroundColor: e.key == icon ? Colors.white : Gh.text,
                        ),
                        iconSize: 18,
                        onPressed: () => setD(() => icon = e.key),
                        icon: Icon(e.value),
                      ),
                  ],
                ),
                const SizedBox(height: Gh.sp),
                Builder(
                  builder: (_) {
                    final shown = [
                      for (final r in _repos)
                        if ('${repoName(r)} ${s.groups[r] ?? ''}'.toLowerCase().contains(query.toLowerCase())) r,
                    ];
                    final allOn = shown.isNotEmpty && shown.every(members.contains);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Text('Repositorios (${members.length})', style: const TextStyle(fontWeight: FontWeight.w600)),
                            const Spacer(),
                            TextButton(
                              onPressed: shown.isEmpty ? null : () => setD(() => allOn ? members.removeAll(shown) : members.addAll(shown)),
                              child: Text(allOn ? 'Desmarcar ${shown.length}' : 'Marcar ${shown.length}'),
                            ),
                          ],
                        ),
                        TextField(
                          style: const TextStyle(fontSize: Gh.fontSize),
                          decoration: const InputDecoration(hintText: 'Buscar repos', prefixIcon: Icon(Icons.search, size: 16)),
                          onChanged: (v) => setD(() => query = v),
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          height: 220,
                          child: shown.isEmpty
                              ? Center(
                                  child: Text('Ningún repo coincide.', style: TextStyle(color: Gh.textSecondary)),
                                )
                              : ListView(
                                  children: [
                                    for (final r in shown)
                                      CheckboxListTile(
                                        dense: true,
                                        visualDensity: VisualDensity.compact,
                                        controlAffinity: ListTileControlAffinity.leading,
                                        value: members.contains(r),
                                        title: Text(repoName(r)),
                                        subtitle: s.groups[r] != null && s.groups[r] != name ? Text('ahora en ${s.groups[r]}') : null,
                                        onChanged: (v) => setD(() => v! ? members.add(r) : members.remove(r)),
                                      ),
                                  ],
                                ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(name == null ? 'Crear' : 'Guardar')),
          ],
        ),
      ),
    );
    final newName = ctrl.text.trim();
    disposeAfterDialog(ctrl);
    if (ok != true || newName.isEmpty) return null;
    await s.update((x) {
      x.groupIcons = {...x.groupIcons}..remove(name);
      x.groupIcons[newName] = icon;
      x.groups = {
        for (final e in x.groups.entries)
          if (e.value != name && !members.contains(e.key)) e.key: e.value,
        for (final r in members) r: newName,
      };
    });
    setState(() {});
    return newName;
  }

  /// Menú "Agregar" del panel de repos. Se abre con el context del Shell y no
  /// con un PopupMenuButton dentro del panel: el panel se cierra al elegir una
  /// opción y, si el menú dependiera de él, Flutter falla en plena animación de
  /// salida ('_dependents.isEmpty').
  Future<void> _addMenu(BuildContext button) {
    final box = button.findRenderObject()! as RenderBox;
    return _addMenuAt(box.localToGlobal(Offset(0, box.size.height)));
  }

  /// Menú de la barra "Rama actual": lo mismo que su desplegable, a mano.
  /// Menú de una rama local: la actual (barra) o cualquiera de la lista.
  Future<void> _branchMenu(Offset at, {String? name}) async {
    final repo = _repo!, b = _branch!, origin = _origins[repo];
    final branch = name ?? b.name, current = branch == b.name;
    final (bases, remoteMain) = await baseBranches(repo);
    final published = await publishedSha(repo, branch) != null;
    if (!mounted) return;
    final shared = isSharedBranch(branch, remoteMain: remoteMain);
    final web = webName(origin);
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        if (name == null) ...[
          menuItem('switch', Icons.call_split, 'Cambiar de rama…'),
          menuItem('new', Icons.add, 'Nueva rama…'),
          const PopupMenuDivider(),
        ],
        current
            ? menuItem('merge', Icons.merge, 'Traer cambios de otra rama…')
            : menuItem('merge', Icons.merge, 'Traer sus cambios a "${b.name}"…'),
        if (web != null && published && remoteMain != 'origin/$branch') menuItem('pr', Icons.call_merge, 'Crear pull request…'),
        if (web != null) menuItem('prs', Icons.list_alt, 'Ver los pull requests'),
        const PopupMenuDivider(),
        menuItem('copy', Icons.content_copy, 'Copiar nombre de la rama'),
        if (web != null && published) menuItem('web', Icons.open_in_new, 'Ver la rama en $web'),
        // Una rama de todos no se toca; sin remoto (repo local) sí se renombra.
        if (!shared || origin == null) ...[
          const PopupMenuDivider(),
          menuItem('rename', Icons.drive_file_rename_outline, 'Renombrar…'),
          if (!current && !shared) menuItem('delete', Icons.delete_outline, 'Eliminar…', danger: true),
        ],
      ],
    );
    if (action == null || !mounted) return;
    setState(() => _foldout = action == 'switch' ? Foldout.branches : Foldout.none);
    switch (action) {
      case 'new':
        await _newBranch();
      case 'merge':
        await _mergeFrom(current ? null : branch);
      case 'pr':
        await _newPullRequest(branch, bases, remoteMain);
      case 'prs':
        await _openWeb(pullRequestsUrl(origin));
      case 'copy':
        await Clipboard.setData(ClipboardData(text: branch));
      case 'web':
        await _openWeb(branchWebUrl(origin, branch));
      case 'rename':
        await _renameBranch(branch);
      case 'delete':
        await _deleteBranch(branch);
    }
  }

  /// Menú de una rama que solo está en el remoto. Nada que la cambie: puede ser
  /// de otra persona.
  Future<void> _remoteBranchMenu(String ref, Offset at) async {
    final web = webName(_origins[_repo]), short = ref.substring(ref.indexOf('/') + 1);
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        menuItem('merge', Icons.merge, 'Traer sus cambios a "${_branch?.name}"…'),
        menuItem('copy', Icons.content_copy, 'Copiar nombre de la rama'),
        if (web != null) menuItem('web', Icons.open_in_new, 'Ver la rama en $web'),
      ],
    );
    if (action == null || !mounted) return;
    setState(() => _foldout = Foldout.none);
    switch (action) {
      case 'merge':
        await _mergeFrom(ref);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: short));
      case 'web':
        await _openWeb(branchWebUrl(_origins[_repo], short));
    }
  }

  /// Corre [op] con la cuenta del repo; si la sesión venció, login y otra vez.
  /// Devuelve si salió bien (si no, ya lo avisó).
  Future<bool> _remoteOp(Future<void> Function(Map<String, String> env) op) async {
    final repo = _repo!, account = _account;
    setState(() => _syncing = true);
    try {
      await op(await gitAuthEnv(account, _origins[repo]));
      return true;
    } on GitException catch (e) {
      if (isAuthError(e.message) && account != null && mounted && await askLogin(context, account, targetOf(_origins[repo]))) {
        return _remoteOp(op);
      }
      _snack(e.friendly);
      return false;
    } finally {
      if (mounted) setState(() => _syncing = false);
      await _refresh();
    }
  }

  static const _notYours = 'este repo es del trabajo o de otra persona, y ahí MickHub no cambia ramas del remoto';

  Future<void> _renameBranch(String branch) async {
    final repo = _repo!, web = webName(_origins[repo]) ?? 'el remoto';
    final published = await publishedSha(repo, branch) != null;
    if (!mounted) return;
    if (published && !ownsRemote(_origins[repo], _account)) {
      return _snack('"$branch" ya está publicada y $_notYours. Si quieres otro nombre, crea una rama nueva desde ella.');
    }
    final ctrl = TextEditingController(text: branch);
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Renombrar rama', style: TextStyle(fontSize: 14)),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(controller: ctrl, autofocus: true, onSubmitted: (v) => Navigator.pop(c, v)),
              const SizedBox(height: Gh.sp),
              Text(
                published
                    ? 'También cambia en $web: se sube con el nombre nuevo (con los commits que falten subir) y se quita el viejo. '
                          'Si tiene un pull request abierto, se cierra.'
                    : 'Solo existe en tu máquina: no cambia nada en el remoto.',
                style: TextStyle(color: published ? Gh.modified : Gh.textSecondary),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(c, ctrl.text), child: const Text('Renombrar')),
        ],
      ),
    );
    disposeAfterDialog(ctrl);
    final to = branchName(name ?? '');
    if (to.isEmpty || to == branch) return;
    if (await _remoteOp((env) => renameBranch(repo, branch, to, remote: published, env: env))) {
      _snack('"$branch" ahora se llama "$to".');
    }
  }

  Future<void> _deleteBranch(String branch) async {
    final repo = _repo!, web = webName(_origins[repo]) ?? 'el remoto';
    final published = await publishedSha(repo, branch) != null, own = ownsRemote(_origins[repo], _account);
    final (local, both) = await (onlyInBranch(repo, branch), onlyInBranch(repo, branch, alsoRemote: true)).wait;
    if (!mounted) return;
    var remote = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) {
          final lost = remote ? both : local;
          return AlertDialog(
            title: Text('Eliminar la rama "$branch"', style: const TextStyle(fontSize: 14)),
            scrollable: true,
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (lost.isEmpty)
                    const Text('Todos sus commits están también en otra rama o en el remoto: no se pierde nada.')
                  else ...[
                    Text(
                      lost.length == 1
                          ? 'Tiene 1 commit que no está en ningún otro lado:'
                          : 'Tiene ${lost.length} commits que no están en ningún otro lado:',
                      style: const TextStyle(color: Gh.deleted),
                    ),
                    for (final k in lost.take(5)) Text('  • ${k.summary}', overflow: TextOverflow.ellipsis),
                    if (lost.length > 5) Text('  y ${lost.length - 5} más'),
                  ],
                  const SizedBox(height: Gh.sp),
                  if (published && own)
                    InkWell(
                      onTap: () => setD(() => remote = !remote),
                      child: Row(
                        children: [
                          Checkbox(value: remote, onChanged: (v) => setD(() => remote = v!)),
                          Expanded(child: Text('Eliminarla también en $web')),
                        ],
                      ),
                    )
                  else if (published)
                    Text('Solo se borra tu copia. En $web sigue igual: $_notYours.', style: TextStyle(color: Gh.textSecondary)),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: Gh.deleted),
                onPressed: () => Navigator.pop(c, true),
                child: Text(remote ? 'Eliminar aquí y en $web' : 'Eliminar'),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true) return;
    String? sha;
    if (!await _remoteOp((env) async => sha = await deleteBranch(repo, branch, remote: remote, env: env)) || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 12),
        persist: false,
        content: Text(remote ? 'Se eliminó "$branch" aquí y en $web.' : 'Se eliminó "$branch" de tu máquina.'),
        action: SnackBarAction(
          label: 'Deshacer',
          onPressed: () async {
            try {
              await restoreBranch(repo, branch, sha!);
              _snack(remote ? '"$branch" volvió a tu máquina. Publícala si la quieres otra vez en $web.' : '"$branch" volvió.');
            } on GitException catch (e) {
              _snack(e.friendly);
            }
            await _refresh();
          },
        ),
      ),
    );
  }

  /// Trae otra rama a la actual con merge (en el trabajo: poner la rama personal
  /// al día con la general). Sin [from], propone la principal del remoto.
  Future<void> _mergeFrom(String? from) async {
    final repo = _repo!, account = _account, into = _branch!.name;
    if (await mergeState(repo) != MergeState.none) return _snack('Hay un conflicto sin terminar: resuélvelo primero en Cambios.');
    var fetched = true;
    if (_origins[repo] != null) {
      setState(() => _syncing = true);
      try {
        await git(['fetch', '--prune'], cwd: repo, env: await gitAuthEnv(account, _origins[repo]));
        _lastFetch[repo] = DateTime.now();
      } on GitException {
        fetched = false; // sin red o sesión vencida: se puede con lo último traído
      } finally {
        if (mounted) setState(() => _syncing = false);
      }
    }
    final all = (await branchBases(repo)).where((b) => b != into).toList();
    if (all.isEmpty) return _snack('No hay otra rama de donde traer.');
    final (_, main) = await baseBranches(repo);
    var ref = [
      from,
      main,
      'origin/main',
      'origin/master',
      'origin/desarrollo',
      'origin/develop',
    ].firstWhere(all.contains, orElse: () => all.first)!;
    var count = commitsToMerge(repo, ref);
    if (!mounted) return;
    final n = await showDialog<int>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => FutureBuilder(
          future: count,
          builder: (c, snap) {
            final n = snap.connectionState == ConnectionState.done ? snap.data : null;
            return AlertDialog(
              title: Text('Traer cambios a "$into"', style: const TextStyle(fontSize: 14)),
              content: SizedBox(
                width: 440,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text('Desde  '),
                        Expanded(
                          child: DropdownButton<String>(
                            value: ref,
                            isExpanded: true,
                            isDense: true,
                            items: [
                              for (final b in all)
                                DropdownMenuItem(
                                  value: b,
                                  child: Text(b, overflow: TextOverflow.ellipsis),
                                ),
                            ],
                            onChanged: (v) => setD(() {
                              ref = v!;
                              count = commitsToMerge(repo, ref);
                            }),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Gh.sp),
                    Text(switch (n) {
                      null => 'Contando…',
                      0 => '"$into" ya tiene todo lo de $ref.',
                      1 => 'Entra 1 commit. No se sube nada hasta que hagas push.',
                      _ => 'Entran $n commits. No se sube nada hasta que hagas push.',
                    }),
                    if (!fetched)
                      const Padding(
                        padding: EdgeInsets.only(top: Gh.sp),
                        child: Text(
                          'No pude hacer fetch: esto es lo último que se había traído del remoto.',
                          style: TextStyle(color: Gh.modified),
                        ),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
                FilledButton(onPressed: (n ?? 0) == 0 ? null : () => Navigator.pop(c, n), child: const Text('Traer')),
              ],
            );
          },
        ),
      ),
    );
    if (n == null) return;
    final done = n == 1 ? 'Entró 1 commit de $ref.' : 'Entraron $n commits de $ref.';
    Future<void> run({bool autostash = false}) async {
      await mergeBranch(repo, ref, identity: account?.identityArgs ?? const [], autostash: autostash);
      final clash = await mergeState(repo) == MergeState.stash;
      if (clash) setState(() => _tab = RepoTab.changes);
      _snack(clash ? '$done Chocaron con tus cambios sin commitear: resuélvelo en Cambios.' : done);
    }

    try {
      await run();
    } on GitException catch (e) {
      final hit = [
        for (final p in await protectedFiles(repo))
          if (e.message.contains(p.path)) p.path,
      ];
      final blocking = pullBlockedBy(e.message);
      if (await mergeState(repo) == MergeState.merge) {
        setState(() => _tab = RepoTab.changes);
        _snack('Hay conflictos. Resuélvelos en Cambios (aviso naranja arriba) o aborta el merge.');
      } else if (hit.isNotEmpty) {
        await _protectedConflict(hit);
      } else if (blocking != null && await _askAutostash(blocking)) {
        try {
          await run(autostash: true);
        } on GitException catch (e2) {
          if (await mergeState(repo) == MergeState.merge) setState(() => _tab = RepoTab.changes);
          _snack(e2.friendly);
        }
      } else if (blocking == null) {
        _snack(e.friendly);
      }
    } finally {
      await _refresh();
    }
  }

  /// Abre en el navegador el formulario del pull request de [branch].
  Future<void> _newPullRequest(String branch, List<String> bases, String? main) async {
    final remote = {
      for (final b in bases)
        if (b.startsWith('origin/')) b.substring(7),
    };
    final base = [
      main?.substring(7),
      'main',
      'master',
      'desarrollo',
      'develop',
    ].firstWhere((b) => remote.contains(b) && b != branch, orElse: () => null);
    if (base == null) return _openWeb(pullRequestsUrl(_origins[_repo]));
    await _openWeb(newPullRequestUrl(_origins[_repo], branch, base));
    if (branch == _branch?.name && _branch!.ahead > 0) {
      _snack(
        'Tienes ${_branch!.ahead == 1 ? '1 commit' : '${_branch!.ahead} commits'} sin subir: no saldrán en el pull request hasta que hagas push.',
      );
    }
  }

  /// Menú del botón de sincronizar: cada acción por separado, para no depender
  /// de lo que el botón elija (por ejemplo traer aunque haya algo para subir).
  Future<void> _syncMenu(Offset at) async {
    final b = _branch!;
    final hasRemote = _origins[_repo] != null;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        if (hasRemote) ...[
          menuItem('fetch', Icons.sync, 'Fetch (ver si hay cambios)'),
          menuItem('pull', Icons.download, b.behind > 0 ? 'Pull (traer ${b.behind})' : 'Pull (traer)'),
          menuItem('push', Icons.upload, b.ahead > 0 ? 'Push (subir ${b.ahead})' : 'Push (subir)'),
        ] else
          menuItem('publish', Icons.cloud_upload_outlined, 'Publicar repositorio…'),
      ],
    );
    if (action == 'publish') return _publish();
    if (action != null) await _sync(only: action);
  }

  Future<void> _addMenuAt(Offset at) async {
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        menuItem('clone', Icons.download, 'Clonar repositorio…'),
        menuItem('new', Icons.add_box_outlined, 'Nuevo repositorio…'),
        menuItem('local', Icons.create_new_folder_outlined, 'Agregar repositorio local…'),
        const PopupMenuDivider(),
        menuItem('group', Icons.workspaces_outline, 'Nuevo grupo…'),
      ],
    );
    switch (action) {
      case 'clone':
        await _clone();
      case 'new':
        await _newRepo();
      case 'local':
        await _addLocal();
      case 'group':
        setState(() => _foldout = Foldout.none);
        await _editGroup();
    }
  }

  Future<void> _groupMenu(String group, Offset at) async {
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        menuItem('expand', Icons.unfold_more, 'Expandir todo'),
        menuItem('collapse', Icons.unfold_less, 'Contraer todo'),
        // "Sin grupo" ('') no se edita ni se borra.
        if (group.isNotEmpty) ...[
          const PopupMenuDivider(),
          menuItem('edit', Icons.edit_outlined, 'Editar grupo (nombre, ícono, repos)…'),
          const PopupMenuDivider(),
          menuItem('delete', Icons.delete_outline, 'Eliminar grupo', danger: true),
        ],
      ],
    );
    if (action == 'expand') await s.update((x) => x.collapsedGroups = []);
    if (action == 'collapse') await s.update((x) => x.collapsedGroups = [...x.allGroups(), '']);
    if (action == 'expand' || action == 'collapse') setState(() {});
    if (action == 'edit') await _editGroup(group);
    if (action == 'delete') {
      // Los repos no se tocan: solo pasan a "Sin grupo".
      await s.update((x) {
        x.groupIcons = {...x.groupIcons}..remove(group);
        x.groups = {...x.groups}..removeWhere((_, g) => g == group);
      });
      setState(() {});
    }
  }

  Future<void> _newBranch() async {
    setState(() => _foldout = Foldout.none);
    final repo = _repo!;
    final bases = await branchBases(repo);
    final changes = await status(repo);
    if (!mounted) return;
    final ctrl = TextEditingController();
    var base = _branch?.name ?? bases.first;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) => AlertDialog(
          backgroundColor: Gh.bg,
          title: const Text('Nueva rama local', style: TextStyle(fontSize: 14)),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  decoration: const InputDecoration(hintText: 'Nombre (p. ej. fix-login)'),
                  onSubmitted: (_) => Navigator.pop(c, true),
                ),
                const SizedBox(height: Gh.sp),
                Row(
                  children: [
                    const Text('Basada en  '),
                    Expanded(
                      child: DropdownButton<String>(
                        value: bases.contains(base) ? base : null,
                        isExpanded: true,
                        isDense: true,
                        items: [
                          for (final b in bases)
                            DropdownMenuItem(
                              value: b,
                              child: Text(b, overflow: TextOverflow.ellipsis),
                            ),
                        ],
                        onChanged: (v) => setD(() => base = v!),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Gh.sp),
                Text(
                  changes.isEmpty
                      ? 'Solo existe en tu máquina hasta que la publiques.'
                      : 'Los ${changes.length} archivos con cambios sin commitear viajan a la rama nueva. '
                            'Si alguno no debe ir (una implementación a medias), apártalo antes desde Cambios.',
                  style: TextStyle(color: Gh.textSecondary),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Crear y cambiar')),
          ],
        ),
      ),
    );
    final name = ctrl.text.trim();
    disposeAfterDialog(ctrl);
    if (ok != true || name.isEmpty) return;
    try {
      await createBranch(repo, name, base);
    } on GitException catch (e) {
      _snack(e.friendly);
    }
    await _refresh();
  }

  Future<void> _showTrash() async {
    final trash = s.trash;
    await showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setD) {
          final entries = trash.list(repo: _repo);
          Future<void> act(Future<void> Function() f) async {
            try {
              await f();
            } catch (e) {
              _snack('$e');
            }
            setD(() {});
            await _refresh();
          }

          return AlertDialog(
            backgroundColor: Gh.bg,
            title: Row(
              children: [
                const Icon(Icons.delete_outline, size: 18),
                const SizedBox(width: 8),
                Text('Papelera de ${repoName(_repo!)}', style: const TextStyle(fontSize: 14)),
              ],
            ),
            content: SizedBox(
              width: 520,
              height: 360,
              child: entries.isEmpty
                  ? Center(
                      child: Text('Vacía. Lo que descartes en Cambios aparece aquí.', style: TextStyle(color: Gh.textSecondary)),
                    )
                  : ListView(
                      children: [
                        for (final e in entries)
                          GhRow(
                            height: 40,
                            child: Row(
                              children: [
                                Icon(Icons.insert_drive_file_outlined, size: 16, color: Gh.textSecondary),
                                const SizedBox(width: Gh.sp),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(e.path, overflow: TextOverflow.ellipsis),
                                      Text(
                                        'Descartado ${timeAgo(e.deletedAt)}',
                                        style: TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Restaurar',
                                  iconSize: 16,
                                  onPressed: () => act(() => trash.restore(e)),
                                  icon: const Icon(Icons.restore),
                                ),
                                IconButton(
                                  tooltip: 'Borrar definitivamente',
                                  iconSize: 16,
                                  color: Gh.deleted,
                                  onPressed: () => act(() => trash.delete(e)),
                                  icon: const Icon(Icons.delete_forever_outlined),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
            ),
            actions: [
              if (entries.isNotEmpty)
                TextButton(
                  onPressed: () => act(() async {
                    for (final e in entries) {
                      await trash.delete(e);
                    }
                  }),
                  child: const Text('Vaciar'),
                ),
              FilledButton(onPressed: () => Navigator.pop(c), child: const Text('Cerrar')),
            ],
          );
        },
      ),
    );
  }

  Widget _body() {
    final repo = _repo;
    if (repo == null) {
      return Stack(
        children: [
          const Positioned.fill(child: SceneBackdrop()),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('No hay ningún repositorio abierto', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: Gh.sp * 2),
                FilledButton.icon(
                  onPressed: _clone,
                  icon: const Icon(Icons.download, size: 16),
                  label: const Text('Clonar un repositorio'),
                ),
                const SizedBox(height: Gh.sp),
                TextButton(onPressed: _addLocal, child: const Text('Agregar un repositorio local')),
              ],
            ),
          ),
        ],
      );
    }
    Widget layout(Widget sidebar, Widget main) => SplitLayout(
      width: s.sidebarWidth,
      onResize: (dx) => setState(() => s.sidebarWidth = (s.sidebarWidth + dx).clamp(220.0, MediaQuery.sizeOf(context).width - 400)),
      onResizeEnd: () => s.update((_) {}),
      sidebar: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _tabBar(),
          Expanded(child: sidebar),
        ],
      ),
      main: main,
    );
    final api = SummaryApi(s.apiUrl, s.apiToken);
    if (_tab == RepoTab.summaries && api.enabled) {
      return SummariesPane(
        key: ValueKey(repo),
        repo: repo,
        api: api,
        repoId: repoId(_origins[repo], repo),
        layout: layout,
        repos: _profileRepos,
        repoIdOf: (r) => repoId(_origins[r], r),
        // Cómo firma el dueño en ese repo: el nombre y email de su cuenta y su
        // usuario de GitHub (GitHub Desktop firma con el usuario como nombre).
        authorsOf: (r) {
          final a = accountFor(_origins[r], s.accounts, overrideId: s.repoAccounts[r]);
          return a == null ? const [] : [a.gitName, a.gitEmail, ?a.githubUser];
        },
        onOpenCommit: (id, hash) {
          final path = [repo, ..._repos].where((r) => repoId(_origins[r], r) == id).firstOrNull;
          if (path == null) return _snack('Ese repo no está clonado en este equipo.');
          // Pestaña y repo en el mismo frame: el Historial nuevo nace ya con el commit.
          _focusHash = hash;
          _tab = RepoTab.history;
          path == repo ? setState(() {}) : _open(path);
        },
      );
    }
    return _tab == RepoTab.changes
        ? ChangesPane(
            key: ValueKey(repo),
            repo: repo,
            branch: _branch?.name ?? '',
            tick: _tick,
            layout: layout,
            onCommitted: () {
              petCheer.value++; // la mascota festeja
              _refresh();
            },
            onOpenFolder: _openFolder,
            originUrl: _origins[repo],
            remoteBranch: _branch?.remoteName,
            onOpenEditor: () => _openEditor(repo),
            onFocusFile: (f) => _editorFocus = f,
            trash: s.trash,
            editorCommand: s.editorCommand,
            account: _account,
            summaries: api,
            onOpenSession: _openClaudeSession,
          )
        : HistoryPane(
            key: ValueKey(repo),
            repo: repo,
            tick: _tick,
            layout: layout,
            onChanged: _refresh,
            account: _account,
            originUrl: _origins[repo],
            editorCommand: s.editorCommand,
            summaries: api,
            onOpenSession: _openClaudeSession,
            onAmend: () {
              setState(() => _tab = RepoTab.changes);
              _refresh();
            },
            // ponytail: se consume al construir; el Historial solo lo lee al nacer.
            focusHash: () {
              final h = _focusHash;
              _focusHash = null;
              return h;
            }(),
          );
  }

  Widget _tabBar() {
    Widget tab(RepoTab t, String label) => Expanded(
      child: InkWell(
        onTap: () => setState(() => _tab = t),
        hoverColor: Gh.hover,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border(
              right: t != RepoTab.summaries ? Gh.divider : BorderSide.none,
              bottom: _tab == t ? BorderSide(color: Gh.blue, width: 3) : Gh.divider,
            ),
          ),
          child: Text(label, style: TextStyle(fontWeight: _tab == t ? FontWeight.w600 : FontWeight.normal)),
        ),
      ),
    );
    return SizedBox(
      height: Gh.tabBarHeight,
      child: Row(
        children: [
          tab(RepoTab.changes, 'Cambios'),
          tab(RepoTab.history, 'Historial'),
          if (SummaryApi(s.apiUrl, s.apiToken).enabled) tab(RepoTab.summaries, 'Resúmenes'),
        ],
      ),
    );
  }

  /// Como la lista de Desktop: punto si hay cambios sin commitear y ↓↑ si hay
  /// commits para traer o subir.
  Widget? _repoBadges(String repo) {
    final sum = _summaries[repo];
    if (sum == null) return null;
    final b = sum.branch;
    if (sum.changes == 0 && b.ahead == 0 && b.behind == 0) return null;
    Widget count(IconData icon, int n) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: Gh.textSecondary),
        Text(
          '$n',
          style: TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary),
        ),
      ],
    );
    return Hint(
      message: [
        if (sum.changes > 0) sum.changes == 1 ? '1 archivo cambiado' : '${sum.changes} archivos cambiados',
        if (b.behind > 0) '${b.behind} para traer',
        if (b.ahead > 0) '${b.ahead} para subir',
      ].join(' · '),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          if (b.behind > 0) count(Icons.arrow_downward, b.behind),
          if (b.ahead > 0) count(Icons.arrow_upward, b.ahead),
          if (sum.changes > 0) Icon(Icons.circle, size: 8, color: Gh.link),
        ],
      ),
    );
  }

  /// Repos del perfil elegido: los de esa cuenta (según el remoto o la forzada)
  /// y los que no son de ninguna, para que un repo sin remoto no desaparezca.
  List<String> get _profileRepos {
    final p = s.profile;
    if (p.isEmpty || !s.accounts.any((a) => a.id == p)) return _repos;
    return [
      for (final r in _repos)
        if ((accountFor(_origins[r], s.accounts, overrideId: s.repoAccounts[r])?.id ?? p) == p) r,
    ];
  }

  /// Personal / Trabajo / Todos: solo con dos cuentas o más.
  Widget _profileBar() {
    final active = s.accounts.any((a) => a.id == s.profile) ? s.profile : '';
    Widget chip(String id, String label) => Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: Gh.fontSizeSm)),
        selected: active == id,
        visualDensity: VisualDensity.compact,
        onSelected: (_) => s.update((x) => x.profile = id),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(Gh.sp, Gh.sp, Gh.sp, 0),
      child: Row(
        children: [
          Icon(Icons.person_outline, size: 14, color: Gh.textSecondary),
          const SizedBox(width: 6),
          for (final a in s.accounts) chip(a.id, a.label),
          chip('', 'Todos'),
        ],
      ),
    );
  }

  Widget _repoList() => s.accounts.length < 2
      ? _repoFilterList()
      : Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _profileBar(),
            Expanded(child: _repoFilterList()),
          ],
        );

  Widget _repoFilterList() => _FilterList(
    key: ValueKey('repos-${s.profile}'),
    items: _profileRepos,
    label: repoName,
    icon: Icons.book_outlined,
    selected: _repo,
    header: 'Repositorios locales',
    group: (r) => s.groups[r],
    // Los grupos vacíos se ven en todos los perfiles; los demás, donde tienen repos.
    allGroups: [
      for (final g in s.allGroups())
        if (!s.groups.values.contains(g)) g,
    ],
    groupIcon: (g) => groupIcon(s.groupIcons[g]),
    onGroupSecondary: _groupMenu,
    collapsed: s.collapsedGroups.toSet(),
    onCollapsed: (c) => s.update((x) => x.collapsedGroups = c.toList()),
    groupFilter: s.groupFilter.toSet(),
    onGroupFilter: (f) => s.update((x) => x.groupFilter = f.toList()),
    onSecondary: _repoMenu,
    trailing: _repoBadges,
    hint: 'Filtrar',
    emptyText: s.reposDir == null ? 'No hay repositorios. Clona uno o agrega uno local.' : 'No hay repositorios en ${s.reposDir}.',
    action: Builder(
      builder: (button) => InkWell(
        borderRadius: BorderRadius.circular(Gh.radius),
        onTap: () => _addMenu(button),
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: Gh.sp),
          decoration: BoxDecoration(color: Gh.hover, borderRadius: BorderRadius.circular(Gh.radius)),
          child: const Row(children: [Text('Agregar'), Icon(Icons.arrow_drop_down, size: 18)]),
        ),
      ),
    ),
    onBackgroundSecondary: _addMenuAt,
    onTap: _open,
  );

  Widget _branchList() => FutureBuilder(
    future: allBranches(_repo!),
    builder: (_, snap) {
      final (local, remote) = snap.data ?? (const <String>[], const <String>[]);
      return _FilterList(
        items: [...local, ...remote],
        label: (b) => b,
        icon: Icons.call_split,
        selected: _branch?.name,
        header: 'Ramas',
        // Con remotas, dos encabezados plegables y su filtro; sin remotas, la lista plana.
        group: remote.isEmpty ? null : (b) => remote.contains(b) ? 'Remotas' : 'Locales',
        hint: 'Filtrar ramas',
        emptyText: snap.hasData ? 'No hay ramas.' : 'Cargando…',
        action: OutlinedButton.icon(onPressed: _newBranch, icon: const Icon(Icons.add, size: 16), label: const Text('Nueva rama')),
        onSecondary: (b, at) => remote.contains(b) ? _remoteBranchMenu(b, at) : _branchMenu(at, name: b),
        onTap: (b) => b == _branch?.name ? setState(() => _foldout = Foldout.none) : _switchBranch(b, remote: remote.contains(b)),
      );
    },
  );
}

/// Botón de la barra: ícono, título chico gris arriba y etiqueta en negrita,
/// con borde negro a la derecha (`.toolbar-button` de Desktop).
class ToolbarButton extends StatelessWidget {
  const ToolbarButton({
    super.key,
    required this.width,
    required this.icon,
    required this.title,
    required this.label,
    this.onTap,
    this.onSecondary,
    this.open = false,
    this.dropdown = false,
    this.spinning = false,
  });
  final double width;
  final IconData icon;
  final String title, label;
  final VoidCallback? onTap;
  final ValueChanged<Offset>? onSecondary;
  final bool open, dropdown, spinning;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final fg = enabled ? Gh.text : Gh.textSecondary;
    return SizedBox(
      width: width,
      child: Material(
        color: open ? Gh.bg : Colors.transparent,
        child: InkWell(
          onTap: onTap,
          onSecondaryTapUp: onSecondary == null ? null : (d) => onSecondary!(d.globalPosition),
          hoverColor: Gh.hover,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: Gh.sp),
            decoration: const BoxDecoration(
              border: Border(right: BorderSide(color: Colors.black)),
            ),
            child: Row(
              children: [
                spinning
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(icon, size: 16, color: fg),
                const SizedBox(width: Gh.sp),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (title.isNotEmpty)
                        Text(
                          title,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary),
                        ),
                      Text(
                        label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w600, color: fg),
                      ),
                    ],
                  ),
                ),
                if (dropdown) Icon(open ? Icons.arrow_drop_up : Icons.arrow_drop_down, size: 18, color: fg),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Lista filtrable de los desplegables (repos, ramas), como `.filter-list`.
/// Si se da [group], los elementos se agrupan con su encabezado y aparece un
/// selector para filtrar por grupo; el texto también busca en el nombre del grupo.
class _FilterList extends StatefulWidget {
  const _FilterList({
    super.key,
    required this.items,
    required this.label,
    required this.icon,
    required this.selected,
    required this.header,
    required this.hint,
    required this.emptyText,
    required this.onTap,
    this.action,
    this.group,
    this.allGroups = const [],
    this.groupIcon,
    this.onGroupSecondary,
    this.onSecondary,
    this.trailing,
    this.onBackgroundSecondary,
    this.collapsed = const {},
    this.onCollapsed,
    this.groupFilter = const {},
    this.onGroupFilter,
  });
  final List<String> items;
  final String Function(String) label;
  final IconData icon;
  final String? selected;
  final String header, hint, emptyText;
  final ValueChanged<String> onTap;
  final Widget? action;
  final String? Function(String)? group;
  final List<String> allGroups;
  final IconData Function(String group)? groupIcon;
  final void Function(String group, Offset at)? onGroupSecondary;
  final void Function(String item, Offset at)? onSecondary;
  final Widget? Function(String item)? trailing;

  /// Clic derecho en el espacio vacío de la lista (fuera de las filas).
  final ValueChanged<Offset>? onBackgroundSecondary;

  /// Grupos contraídos ('' = sin grupo) y grupos marcados en el filtro (vacío =
  /// todos). Los guarda quien usa la lista, para que se recuerden.
  final Set<String> collapsed, groupFilter;
  final ValueChanged<Set<String>>? onCollapsed, onGroupFilter;

  @override
  State<_FilterList> createState() => _FilterListState();
}

class _FilterListState extends State<_FilterList> {
  // A mano y no con `autofocus`: ese no hace nada si algo ya tiene el foco, y
  // recién abierta la app lo tiene el Shell (se escribía y no filtraba).
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_FilterList old) {
    super.didUpdateWidget(old);
    // "Expandir/Contraer todo" cambia los contraídos desde fuera.
    if (!setEquals(old.collapsed, widget.collapsed)) {
      _collapsed
        ..clear()
        ..addAll(widget.collapsed);
    }
  }

  void _toggle(String group) {
    setState(() => _collapsed.contains(group) ? _collapsed.remove(group) : _collapsed.add(group));
    widget.onCollapsed?.call({..._collapsed});
  }

  void _setFilter(Set<String> f) {
    setState(() => _filter = f);
    widget.onGroupFilter?.call({...f});
  }

  String _q = '';
  late final Set<String> _collapsed = {...widget.collapsed};
  late Set<String> _filter = {...widget.groupFilter};

  @override
  Widget build(BuildContext context) {
    final groupOf = widget.group ?? (_) => null;
    final q = _q.toLowerCase();
    final groups = {...widget.allGroups, for (final i in widget.items) ?groupOf(i)}.toList()..sort();
    _filter.removeWhere((g) => !groups.contains(g)); // un grupo borrado no debe dejar la lista vacía
    final shown = widget.items.where((i) {
      if (_filter.isNotEmpty && !_filter.contains(groupOf(i))) return false;
      return '${widget.label(i)} ${groupOf(i) ?? ''}'.toLowerCase().contains(q);
    }).toList();

    // Encabezados de grupo (los con nombre primero, alfabéticos) y sus elementos.
    final rows = <Object>[]; // String = elemento, (título, grupo, cantidad) = encabezado
    final byGroup = <String, List<String>>{};
    for (final i in shown) {
      (byGroup[groupOf(i) ?? ''] ??= []).add(i);
    }
    final keys = byGroup.keys.toList()..sort((a, b) => a.isEmpty ? 1 : (b.isEmpty ? -1 : a.compareTo(b)));
    // Al buscar se muestra todo lo que coincide, aunque su grupo esté contraído.
    final searching = q.isNotEmpty;
    for (final k in keys) {
      rows.add((k.isEmpty ? (groups.isEmpty ? widget.header : 'Sin grupo') : k, k, byGroup[k]!.length));
      if (searching || groups.isEmpty || !_collapsed.contains(k)) rows.addAll(byGroup[k]!);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(Gh.sp),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  focusNode: _focus,
                  style: const TextStyle(fontSize: Gh.fontSize),
                  decoration: InputDecoration(hintText: widget.hint, prefixIcon: const Icon(Icons.search, size: 16)),
                  onChanged: (v) => setState(() => _q = v),
                  onSubmitted: (_) => shown.isEmpty ? null : widget.onTap(shown.first),
                ),
              ),
              if (widget.action != null) ...[const SizedBox(width: Gh.sp), widget.action!],
            ],
          ),
        ),
        if (groups.isNotEmpty)
          SizedBox(
            height: 30,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: Gh.sp),
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: const Text('Todos', style: TextStyle(fontSize: Gh.fontSizeSm)),
                    selected: _filter.isEmpty,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => _setFilter({}),
                  ),
                ),
                // Se pueden marcar varios grupos a la vez.
                for (final g in groups)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: FilterChip(
                      avatar: _filter.contains(g) || widget.groupIcon == null ? null : Icon(widget.groupIcon!(g), size: 14),
                      label: Text(g, style: const TextStyle(fontSize: Gh.fontSizeSm)),
                      selected: _filter.contains(g),
                      visualDensity: VisualDensity.compact,
                      onSelected: (on) => _setFilter(on ? {..._filter, g} : ({..._filter}..remove(g))),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          // Clic derecho en el espacio vacío: las filas tienen su propio menú y ganan.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onSecondaryTapUp: widget.onBackgroundSecondary == null ? null : (d) => widget.onBackgroundSecondary!(d.globalPosition),
            child: shown.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(Gh.sp),
                    child: Text(searching ? 'Nada coincide con "$_q".' : widget.emptyText, style: TextStyle(color: Gh.textSecondary)),
                  )
                : ListView.builder(
                    itemCount: rows.length,
                    itemExtent: Gh.rowHeight,
                    itemBuilder: (_, i) {
                      final r = rows[i];
                      if (r is (String, String, int)) {
                        final (title, key, count) = r;
                        final named = groups.contains(key);
                        final foldable = groups.isNotEmpty && !searching;
                        final open = !_collapsed.contains(key);
                        return InkWell(
                          onTap: foldable ? () => _toggle(key) : null,
                          onSecondaryTapUp: groups.isNotEmpty && widget.onGroupSecondary != null
                              ? (d) => widget.onGroupSecondary!(key, d.globalPosition)
                              : null,
                          child: Container(
                            alignment: Alignment.bottomLeft,
                            padding: const EdgeInsets.fromLTRB(Gh.sp, 0, Gh.sp, 4),
                            child: Row(
                              children: [
                                if (foldable) ...[
                                  Icon(open ? Icons.expand_more : Icons.chevron_right, size: 16, color: Gh.textSecondary),
                                  const SizedBox(width: 2),
                                ],
                                if (named && widget.groupIcon != null) ...[
                                  Icon(widget.groupIcon!(key), size: 14, color: Gh.link),
                                  const SizedBox(width: 6),
                                ],
                                Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                                if (foldable && !open)
                                  Text(
                                    '  $count',
                                    style: TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary),
                                  ),
                              ],
                            ),
                          ),
                        );
                      }
                      final item = r as String;
                      return GhRow(
                        selected: item == widget.selected,
                        onTap: () => widget.onTap(item),
                        onSecondary: widget.onSecondary == null ? null : (at) => widget.onSecondary!(item, at),
                        child: Row(
                          children: [
                            Icon(widget.icon, size: 14, color: Gh.textSecondary),
                            const SizedBox(width: Gh.sp),
                            Expanded(child: Text(widget.label(item), overflow: TextOverflow.ellipsis)),
                            ?widget.trailing?.call(item),
                            if (item == widget.selected) ...[const SizedBox(width: 6), const Icon(Icons.check, size: 14)],
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }
}
