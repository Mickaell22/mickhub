import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'settings.dart';
import 'summaries.dart';
import 'system.dart';
import 'theme.dart';

/// Lo que se le pega a Claude Code para que instale cada parte. Las guías viven
/// en el repo, así no se desactualizan con la app instalada.
const _repoUrl = 'https://github.com/Mickaell22/mickhub';
const _askClaudeCli =
    'Lee la sección "Claude Code por MickHub" del README de $_repoUrl y déjame instalado el comando `mickhub` con sus hooks '
    'en este equipo. Conserva lo que ya haya en mi settings.json de Claude Code y avísame antes de cada cambio.';
const _askClaudeApi =
    'Lee docs/INSTALACION.md de $_repoUrl e instálame la API de resúmenes de MickHub en modo local. '
    'Al final dame la dirección y el token para pegarlos en MickHub.';

const _tips = [
  (Icons.mouse_outlined, 'Clic derecho en casi todo: repos, ramas, archivos, grupos y commits tienen su menú.'),
  (Icons.lock_outline, 'Proteger un archivo: tus cambios locales quedan ahí y nunca se suben.'),
  (Icons.create_new_folder_outlined, 'Grupos de cambios: separa dos tareas del mismo repo y commitea cada una por su lado.'),
  (Icons.archive_outlined, 'Apartar: guarda cambios a medias con nombre para cambiar de rama y recuperarlos después.'),
  (Icons.restore_from_trash_outlined, 'Lo que descartas va a la papelera de MickHub: se puede recuperar.'),
  (Icons.keyboard_outlined, 'Ctrl+/ muestra todos los atajos y Ctrl+, la personalización.'),
];

/// Bienvenida y ayuda: sale sola la primera vez y queda en el ícono de ayuda.
Future<void> showWelcome(BuildContext context, Settings s, {required VoidCallback onAccounts, required VoidCallback onClone}) =>
    showDialog<void>(
      context: context,
      builder: (_) => _WelcomeDialog(settings: s, onAccounts: onAccounts, onClone: onClone),
    );

class _WelcomeDialog extends StatefulWidget {
  const _WelcomeDialog({required this.settings, required this.onAccounts, required this.onClone});
  final Settings settings;
  final VoidCallback onAccounts, onClone;

  @override
  State<_WelcomeDialog> createState() => _WelcomeDialogState();
}

class _WelcomeDialogState extends State<_WelcomeDialog> {
  late final _url = TextEditingController(text: widget.settings.apiUrl);
  late final _token = TextEditingController(text: widget.settings.apiToken);
  bool _testing = false, _claude = claudeConnected();
  ({bool ok, String text})? _result;
  String? _copied;

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  /// Guarda solo lo que la API aceptó; los dos campos vacíos apagan la IA.
  Future<void> _saveApi() async {
    final url = _url.text.trim(), token = _token.text.trim();
    final off = url.isEmpty && token.isEmpty;
    if (!off && (url.isEmpty || token.isEmpty)) {
      return setState(() => _result = (ok: false, text: 'Hacen falta los dos: la dirección y el token.'));
    }
    setState(() {
      _testing = true;
      _result = null;
    });
    ({bool ok, String text}) result;
    try {
      if (!off) await SummaryApi(url, token).search(limit: 1);
      await widget.settings.update((s) {
        s.apiUrl = url;
        s.apiToken = token;
      });
      result = (ok: true, text: off ? 'IA apagada.' : 'Conectada. Ya tienes la pestaña Resúmenes.');
    } catch (e) {
      result = (ok: false, text: '$e');
    }
    if (mounted) {
      setState(() {
        _testing = false;
        _result = result;
      });
    }
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _copied = text);
  }

  Widget _copyButton(String text) => OutlinedButton.icon(
    onPressed: () => _copy(text),
    icon: Icon(_copied == text ? Icons.check : Icons.content_copy, size: 14),
    label: Text(_copied == text ? 'Copiado: pégalo en Claude Code' : 'Copiar el pedido para Claude'),
  );

  Widget _state(bool on, String yes, String no) => Text(
    on ? yes : no,
    style: TextStyle(fontSize: Gh.fontSizeSm, color: on ? Gh.added : Gh.textSecondary),
  );

  Widget _card(IconData icon, String title, Widget state, List<Widget> children) => Container(
    margin: const EdgeInsets.only(bottom: Gh.sp),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Gh.box,
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: Gh.border),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 16, color: Gh.textSecondary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
            state,
          ],
        ),
        const SizedBox(height: 8),
        ...children,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final small = TextStyle(fontSize: Gh.fontSizeSm, color: Gh.textSecondary);
    final apiOn = s.apiUrl.isNotEmpty && s.apiToken.isNotEmpty;
    void leaveTo(VoidCallback next) {
      Navigator.pop(context);
      next();
    }

    return AlertDialog(
      title: const Text('Te damos la bienvenida a MickHub', style: TextStyle(fontSize: 16)),
      scrollable: true,
      content: SizedBox(
        width: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _card(
              Icons.flag_outlined,
              'Para empezar',
              _state(s.accounts.isNotEmpty, s.accounts.length == 1 ? '1 cuenta' : '${s.accounts.length} cuentas', 'Sin cuentas'),
              [
                const Text('Agrega tu cuenta de GitHub o Azure DevOps y clona desde la lista de tus repos, sin buscar la dirección.'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(onPressed: () => leaveTo(widget.onAccounts), child: const Text('Cuentas…')),
                    OutlinedButton(onPressed: () => leaveTo(widget.onClone), child: const Text('Clonar un repositorio…')),
                  ],
                ),
              ],
            ),
            _card(Icons.terminal, 'Conectar Claude Code', _state(_claude, 'Conectado', 'Sin conectar'), [
              const Text(
                'Con el comando mickhub, cada sesión de Claude tiene su propio grupo de cambios y commitea solo lo suyo, con tu cuenta. '
                'No sube nada si no se lo pides.',
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _copyButton(_askClaudeCli),
                  if (!_claude)
                    TextButton(onPressed: () => setState(() => _claude = claudeConnected()), child: const Text('Volver a revisar')),
                ],
              ),
            ]),
            _card(Icons.auto_awesome_outlined, 'Desbloquear la IA', _state(apiOn, 'Conectada', 'Apagada'), [
              const Text(
                'Resume qué hizo de verdad cada commit, escribe el mensaje por ti y arma reportes de la semana. Usa tu propia API de MickHub; '
                'la key de la IA se queda en ella, no aquí. El diff de lo que resumes se manda a esa API.',
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _url,
                style: const TextStyle(fontSize: Gh.fontSize),
                decoration: const InputDecoration(isDense: true, labelText: 'Dirección de la API', hintText: 'http://127.0.0.1:8765'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _token,
                obscureText: true,
                style: const TextStyle(fontSize: Gh.fontSize),
                decoration: const InputDecoration(isDense: true, labelText: 'Token (MICKHUB_API_TOKEN)'),
                onSubmitted: (_) => _testing ? null : _saveApi(),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton(onPressed: _testing ? null : _saveApi, child: Text(_testing ? 'Probando…' : 'Probar y guardar')),
                  if (!apiOn) _copyButton(_askClaudeApi),
                ],
              ),
              if (_result case final r?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(r.text, style: TextStyle(color: r.ok ? Gh.added : Gh.deleted)),
                ),
            ]),
            const SizedBox(height: 4),
            const Text('Consejos', style: TextStyle(fontWeight: FontWeight.w600)),
            for (final (icon, text) in _tips)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, size: 14, color: Gh.textSecondary),
                    const SizedBox(width: 8),
                    Expanded(child: Text(text)),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        Text('Vuelve a abrirla con el ícono de ayuda.', style: small),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Listo')),
      ],
    );
  }
}
