import 'dart:async';
import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bluetooth_classic_serial/flutter_bluetooth_classic.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';

void main() => runApp(const SmartCarApp());

class SmartCarApp extends StatelessWidget {
  const SmartCarApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Smart Car',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
        ),
        home: const DeviceScreen(),
      );
}

// ---------------------------------------------------------------------------
// Modele de journal
// ---------------------------------------------------------------------------
enum LogType { capteur, circuit, obstacle, mode, commande, info }

class LogEntry {
  final DateTime time;
  final LogType type;
  final String text;

  LogEntry(this.type, this.text) : time = DateTime.now();

  String get hms =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';

  Map<String, dynamic> toJson() => {
        'time': time.toIso8601String(),
        'type': type.name,
        'text': text,
      };

  String toCsv() => '${time.toIso8601String()},${type.name},"$text"';
}

// ---------------------------------------------------------------------------
// Service d'analyse (envoi des logs capteurs et circuits au serveur)
// ---------------------------------------------------------------------------
class CloudAiService {
  final String endpointUrl;
  final String? apiKey;

  const CloudAiService({
    required this.endpointUrl,
    this.apiKey,
  });

  Future<String> analyzeSession({
    required String deviceName,
    required String mode,
    required int circuitsCount,
    required List<LogEntry> logs,
  }) async {
    final uri = Uri.parse(endpointUrl);
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (apiKey != null && apiKey!.trim().isNotEmpty)
        'Authorization': 'Bearer ${apiKey!.trim()}',
    };

    final payload = {
      'device': deviceName,
      'mode': mode == 'A' ? 'LINE_FOLLOW' : 'MANUAL',
      'circuits_count': circuitsCount,
      'sent_at': DateTime.now().toIso8601String(),
      'logs': logs.take(100).map((e) => e.toJson()).toList(),
    };

    final response = await http
        .post(
          uri,
          headers: headers,
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          return (decoded['analysis'] ??
                  decoded['summary'] ??
                  decoded['result'] ??
                  decoded['message'] ??
                  response.body)
              .toString();
        }
      } catch (_) {}
      return response.body;
    }

    throw Exception('Erreur serveur (${response.statusCode}) : ${response.body}');
  }
}

// ---------------------------------------------------------------------------
// Liaison Bluetooth avec la voiture
//  App -> voiture : F B L R S (commande), A (suivi de ligne), M (manuel),
//                   1..9 (vitesse)
//  Voiture -> app : LOG,<distance_cm>,<ir>,<mode>,<feu>,<phare>
//                   EVT,CIRCUIT,<numero>,<duree_ms>
//                   EVT,OBSTACLE,<distance_cm>
//                   MODE,A|M
// ---------------------------------------------------------------------------
class CarLink extends ChangeNotifier {
  final FlutterBluetoothClassic _bt = FlutterBluetoothClassic();
  StreamSubscription? _dataSub;
  StreamSubscription? _connSub;
  String _buffer = '';

  bool connected = false;
  String deviceName = '';
  String targetAddress = '';
  String mode = 'M';
  int speed = 7;
  int circuits = 0;
  int? distance;
  String ir = '---';
  final List<LogEntry> logs = [];

  void _log(LogType t, String s) {
    logs.insert(0, LogEntry(t, s));
    if (logs.length > 1000) logs.removeLast();
    notifyListeners();
  }

  Future<void> connect(BluetoothDevice d) async {
    await disconnect(sendStop: false);
    targetAddress = d.address;
    deviceName = d.name.isNotEmpty ? d.name : d.address;

    final ok = await _bt.connect(d.address);
    if (!ok) {
      throw Exception('Echec de connexion a $deviceName');
    }

    connected = true;
    _log(LogType.info, 'Connecte a $deviceName');
    notifyListeners();

    _dataSub = _bt.onDataReceived.listen(
      _onDataEvent,
      onError: (err) {
        connected = false;
        _log(LogType.info, 'Erreur Bluetooth : $err');
        notifyListeners();
      },
    );

    _connSub = _bt.onConnectionChanged.listen((state) {
      if (state.deviceAddress == targetAddress && !state.isConnected) {
        connected = false;
        _log(LogType.info, 'Connexion perdue');
        notifyListeners();
      }
    });

    await send('M');
  }

  void _onDataEvent(dynamic event) {
    String chunk = '';
    try {
      final dynamic rawData = event.data;
      if (rawData is List<int>) {
        chunk = utf8.decode(rawData, allowMalformed: true);
      } else if (rawData != null) {
        chunk = rawData.toString();
      }
    } catch (_) {
      chunk = event.toString();
    }

    if (chunk.isEmpty) return;
    _buffer += chunk;
    while (_buffer.contains('\n')) {
      final i = _buffer.indexOf('\n');
      final line = _buffer.substring(0, i).trim();
      _buffer = _buffer.substring(i + 1);
      if (line.isNotEmpty) _parse(line);
    }
  }

  void _parse(String line) {
    final p = line.split(',');
    switch (p[0]) {
      case 'LOG':
        if (p.length >= 4) {
          distance = int.tryParse(p[1]);
          ir = p[2];
          final feu = p.length > 4 ? ' | Feu ${p[4]}' : '';
          final phare = p.length > 5 ? ' | Phare ${p[5]}' : '';
          _log(
            LogType.capteur,
            'Distance ${p[1]} cm | IR ${p[2]} | mode ${p[3]}$feu$phare',
          );
        }
        break;
      case 'EVT':
        if (p.length >= 3 && p[1] == 'CIRCUIT') {
          circuits = int.tryParse(p[2]) ?? circuits + 1;
          final ms = p.length > 3 ? int.tryParse(p[3]) : null;
          _log(
            LogType.circuit,
            'Circuit #$circuits termine${ms != null ? ' en ${(ms / 1000).toStringAsFixed(1)} s' : ''}',
          );
        } else if (p.length >= 2 && p[1] == 'OBSTACLE') {
          _log(
            LogType.obstacle,
            'Obstacle detecte${p.length > 2 ? ' a ${p[2]} cm' : ''} - arret',
          );
        }
        break;
      case 'MODE':
        if (p.length >= 2) {
          mode = p[1];
          _log(
            LogType.mode,
            mode == 'A' ? 'Mode suivi de ligne' : 'Mode manuel',
          );
        }
        break;
      default:
        _log(LogType.info, line);
    }
  }

  Future<void> send(String s) async {
    if (!connected) return;
    try {
      await _bt.sendString(s);
    } catch (e) {
      connected = false;
      _log(LogType.info, 'Envoi impossible : $e');
      notifyListeners();
    }
  }

  Future<void> setMode(String m) async {
    mode = m;
    await send(m);
    _log(LogType.mode, m == 'A' ? 'Mode suivi de ligne' : 'Mode manuel');
  }

  Future<void> setSpeed(int v) async {
    speed = v;
    await send(v.toString());
    notifyListeners();
  }

  Future<void> command(String c) async {
    await send(c);
    if (c != 'S') _log(LogType.commande, 'Commande $c');
  }

  void clearLogs() {
    logs.clear();
    circuits = 0;
    notifyListeners();
  }

  String exportCsv() =>
      'heure,type,message\n${logs.reversed.map((e) => e.toCsv()).join('\n')}';

  Future<void> disconnect({bool sendStop = true}) async {
    if (sendStop && connected) {
      await send('S');
    }
    await _dataSub?.cancel();
    _dataSub = null;
    await _connSub?.cancel();
    _connSub = null;
    try {
      await _bt.disconnect();
    } catch (_) {}
    connected = false;
    notifyListeners();
  }
}

// ---------------------------------------------------------------------------
// Ecran 1 : choix de l'appareil Bluetooth (HC-05 / HC-06 deja appaire)
// ---------------------------------------------------------------------------
class DeviceScreen extends StatefulWidget {
  const DeviceScreen({super.key});

  @override
  State<DeviceScreen> createState() => _DeviceScreenState();
}

class _DeviceScreenState extends State<DeviceScreen> {
  final FlutterBluetoothClassic _bt = FlutterBluetoothClassic();
  List<BluetoothDevice> devices = [];
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await [
      Permission.bluetooth,
      Permission.bluetoothConnect,
      Permission.bluetoothScan,
      Permission.location,
    ].request();
    final enabled = await _bt.isBluetoothEnabled();
    if (!enabled) {
      await _bt.enableBluetooth();
    }
    final list = await _bt.getPairedDevices();
    if (mounted) setState(() => devices = list);
  }

  Future<void> _connect(BluetoothDevice d) async {
    setState(() => busy = true);
    final link = CarLink();
    try {
      await link.connect(d);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => ControlScreen(link: link)),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Connexion impossible : $e')),
        );
      }
    } finally {
      await link.disconnect();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Choisir la voiture')),
        body: busy
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      'Appaire d\'abord le module (HC-05 / HC-06, code 1234 ou 0000) dans les parametres Bluetooth du telephone.',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      children: devices
                          .map(
                            (d) => ListTile(
                              leading: const Icon(Icons.bluetooth),
                              title: Text(d.name.isNotEmpty ? d.name : 'Inconnu'),
                              subtitle: Text(d.address),
                              onTap: () => _connect(d),
                            ),
                          )
                          .toList(),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: _init,
                          icon: const Icon(Icons.bluetooth),
                          label: const Text('Activer BT'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          onPressed: _init,
                          icon: const Icon(Icons.refresh),
                          label: const Text('Actualiser'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      );
}

// ---------------------------------------------------------------------------
// Ecran 2 : controle + journal + analyse
// ---------------------------------------------------------------------------
class ControlScreen extends StatefulWidget {
  final CarLink link;

  const ControlScreen({super.key, required this.link});

  @override
  State<ControlScreen> createState() => _ControlScreenState();
}

class _ControlScreenState extends State<ControlScreen> {
  int tab = 0;
  bool sendingAi = false;

  // Adresse IP du PC qui execute le serveur (meme WiFi que le telephone)
  final CloudAiService cloudAi = const CloudAiService(
    endpointUrl: 'http://192.168.0.49:8000/analyze',
    apiKey: '',
  );

  CarLink get link => widget.link;

  Future<void> _sendToCloudAi() async {
    if (link.logs.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Aucun log a envoyer.')),
      );
      return;
    }

    setState(() => sendingAi = true);
    try {
      final result = await cloudAi.analyzeSession(
        deviceName: link.deviceName,
        mode: link.mode,
        circuitsCount: link.circuits,
        logs: link.logs,
      );
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Analyse de la session'),
          content: SingleChildScrollView(child: Text(result)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Fermer'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Envoi impossible : $e')),
      );
    } finally {
      if (mounted) setState(() => sendingAi = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: link,
        builder: (context, _) => Scaffold(
          appBar: AppBar(
            title: Text(link.deviceName),
            actions: [
              Icon(
                link.connected
                    ? Icons.bluetooth_connected
                    : Icons.bluetooth_disabled,
                color: link.connected ? Colors.green : Colors.red,
              ),
              const SizedBox(width: 12),
            ],
          ),
          body: tab == 0 ? _controlTab() : _logTab(),
          bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) => setState(() => tab = i),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.gamepad),
                label: 'Controle',
              ),
              NavigationDestination(
                icon: Icon(Icons.list_alt),
                label: 'Journal',
              ),
            ],
          ),
        ),
      );

  Widget _controlTab() {
    final auto = link.mode == 'A';
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(
                value: 'M',
                icon: Icon(Icons.gamepad),
                label: Text('Manuel'),
              ),
              ButtonSegment(
                value: 'A',
                icon: Icon(Icons.timeline),
                label: Text('Suivi de ligne'),
              ),
            ],
            selected: {link.mode},
            onSelectionChanged: (s) => link.setMode(s.first),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _stat('Circuits', '${link.circuits}', Icons.flag),
              _stat(
                'Distance',
                link.distance == null ? '--' : '${link.distance} cm',
                Icons.social_distance,
              ),
              _stat('Capteurs IR', link.ir, Icons.sensors),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(Icons.speed),
              Expanded(
                child: Slider(
                  value: link.speed.toDouble(),
                  min: 1,
                  max: 9,
                  divisions: 8,
                  label: '${link.speed}',
                  onChanged: (v) => link.setSpeed(v.round()),
                ),
              ),
            ],
          ),
          const Spacer(),
          if (auto)
            const Column(
              children: [
                Icon(Icons.timeline, size: 64),
                SizedBox(height: 8),
                Text('La voiture suit la ligne toute seule'),
              ],
            )
          else
            _dpad(),
          const Spacer(),
          FilledButton.tonalIcon(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red.shade100,
              minimumSize: const Size.fromHeight(52),
            ),
            onPressed: () => link.command('S'),
            icon: const Icon(Icons.stop_circle),
            label: const Text('STOP'),
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, String value, IconData icon) => Column(
        children: [
          Icon(icon),
          Text(value, style: const TextStyle(fontWeight: FontWeight.bold)),
          Text(label, style: Theme.of(context).textTheme.bodySmall),
        ],
      );

  Widget _dpad() {
    Widget b(String cmd, IconData icon) => _HoldButton(
          icon: icon,
          onDown: () {
            HapticFeedback.lightImpact();
            link.command(cmd);
          },
          onUp: () => link.command('S'),
        );
    return Column(
      children: [
        b('F', Icons.keyboard_arrow_up),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            b('L', Icons.keyboard_arrow_left),
            const SizedBox(width: 72),
            b('R', Icons.keyboard_arrow_right),
          ],
        ),
        b('B', Icons.keyboard_arrow_down),
      ],
    );
  }

  Widget _logTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Chip(
                avatar: const Icon(Icons.flag, size: 18),
                label: Text('${link.circuits} circuit(s)'),
              ),
              const Spacer(),
              IconButton(
                tooltip: 'Analyser la session',
                icon: sendingAi
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.cloud_upload_outlined),
                onPressed: sendingAi ? null : _sendToCloudAi,
              ),
              IconButton(
                tooltip: 'Copier en CSV',
                icon: const Icon(Icons.copy),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: link.exportCsv()));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Journal copie (CSV) dans le presse-papiers'),
                    ),
                  );
                },
              ),
              IconButton(
                tooltip: 'Vider',
                icon: const Icon(Icons.delete_outline),
                onPressed: link.clearLogs,
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            itemCount: link.logs.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, i) {
              final e = link.logs[i];
              return ListTile(
                dense: true,
                leading: Icon(_icon(e.type), color: _color(e.type)),
                title: Text(e.text),
                trailing: Text(e.hms),
              );
            },
          ),
        ),
      ],
    );
  }

  IconData _icon(LogType t) => switch (t) {
        LogType.capteur => Icons.sensors,
        LogType.circuit => Icons.flag,
        LogType.obstacle => Icons.warning_amber,
        LogType.mode => Icons.swap_horiz,
        LogType.commande => Icons.arrow_forward,
        LogType.info => Icons.info_outline,
      };

  Color _color(LogType t) => switch (t) {
        LogType.circuit => Colors.green,
        LogType.obstacle => Colors.red,
        LogType.mode => Colors.indigo,
        _ => Colors.grey,
      };
}

/// Bouton maintenu : commande a l'appui, STOP au relachement.
class _HoldButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onDown;
  final VoidCallback onUp;

  const _HoldButton({
    required this.icon,
    required this.onDown,
    required this.onUp,
  });

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (_) => onDown(),
        onPointerUp: (_) => onUp(),
        onPointerCancel: (_) => onUp(),
        child: Container(
          margin: const EdgeInsets.all(6),
          width: 84,
          height: 84,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Icon(icon, size: 56),
        ),
      );
}
