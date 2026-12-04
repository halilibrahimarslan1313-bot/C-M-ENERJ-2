import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const CimEnerjiApp());
}

// ───────────────────────── RENKLER ─────────────────────────
class C {
  static const bg = Color(0xFF070A12);
  static const card = Color(0xFF111827);
  static const card2 = Color(0xFF1E293B);
  static const amber = Color(0xFFFBBF24);
  static const green = Color(0xFF22C55E);
  static const red = Color(0xFFEF4444);
  static const line = Color(0x1FFFFFFF);
}

class CimEnerjiApp extends StatelessWidget {
  const CimEnerjiApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'CİM ENERJİ - Aslan',
        theme: ThemeData.dark(useMaterial3: true).copyWith(
          scaffoldBackgroundColor: C.bg,
          colorScheme: const ColorScheme.dark(primary: C.amber),
        ),
        home: const HomeScreen(),
      );
}

// ───────────────────── ROBOT BAĞLANTISI ─────────────────────
/// WebSocket, telemetri, ping ve watchdog tek yerde.
/// Telemetri YALNIZCA ESP32'den gelen veriyle dolar.
class RobotLink extends ChangeNotifier {
  WebSocketChannel? _ch;
  StreamSubscription? _sub;
  Timer? _tick;
  DateTime? _lastData;

  String address = '192.168.4.1:81';
  bool connected = false;
  bool connecting = false;
  String status = 'Bağlı değil — robotun Wi-Fi ağına bağlanın';
  int uptime = 0;

  int? battery;
  bool esp = false, btsLeft = false, btsRight = false, brush = false;
  bool frontAlarm = false, rearAlarm = false;
  String mode = 'DUR';
  String speed = '';

  bool get alarm => frontAlarm || rearAlarm;

  Future<void> connect(String addr) async {
    if (connecting) return;
    address = addr.trim();
    await _close();
    connecting = true;
    status = 'ws://$address bağlanılıyor...';
    notifyListeners();

    try {
      final ch = WebSocketChannel.connect(Uri.parse('ws://$address'));
      await ch.ready.timeout(const Duration(seconds: 4));
      _ch = ch;
      connected = true;
      esp = true;
      uptime = 0;
      _lastData = DateTime.now();
      status = 'Bağlandı — canlı veri bekleniyor';
      _sub = ch.stream.listen(
        _onData,
        onDone: () => _reset('Bağlantı kesildi'),
        onError: (_) => _reset('İletişim hatası'),
      );
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
      ch.sink.add('DURUM_SOR');
    } catch (_) {
      await _close();
      _reset('Robot yanıt vermedi. Telefonun Wi-Fi ayarından robot ağına bağlanın.');
    }
    connecting = false;
    notifyListeners();
  }

  void _onTick() {
    if (!connected) return;
    if (_lastData != null && DateTime.now().difference(_lastData!).inSeconds > 5) {
      _reset('Veri akışı kesildi (zaman aşımı)');
      return;
    }
    uptime++;
    if (uptime % 2 == 0) _ch?.sink.add('PING');
    notifyListeners();
  }

  void _onData(dynamic raw) {
    _lastData = DateTime.now();
    try {
      final d = jsonDecode(raw as String) as Map<String, dynamic>;
      if (d['pil'] is num) battery = (d['pil'] as num).toInt();
      if (d.containsKey('esp')) esp = d['esp'] == true;
      if (d.containsKey('bts_sol')) btsLeft = d['bts_sol'] == true;
      if (d.containsKey('bts_sag')) btsRight = d['bts_sag'] == true;
      if (d.containsKey('firca_su')) brush = d['firca_su'] == true;
      if (d.containsKey('on_lazer')) frontAlarm = d['on_lazer'] == true;
      if (d.containsKey('arka_lazer')) rearAlarm = d['arka_lazer'] == true;
      if (d.containsKey('mod')) mode = d['mod'].toString();
      if (d.containsKey('hiz')) speed = d['hiz'].toString();
      status = 'Canlı veri akışı aktif';
    } catch (_) {
      status = 'ESP32: $raw';
    }
    notifyListeners();
  }

  /// Komut gönderir. Bağlantı yoksa false döner.
  bool send(String cmd) {
    if (!connected || _ch == null) return false;
    try {
      _ch!.sink.add(cmd);
      return true;
    } catch (_) {
      _reset('Komut gönderilirken bağlantı koptu');
      return false;
    }
  }

  Future<void> _close() async {
    _tick?.cancel();
    await _sub?.cancel();
    _sub = null;
    try {
      await _ch?.sink.close();
    } catch (_) {}
    _ch = null;
  }

  void _reset(String reason) {
    _close();
    connected = false;
    battery = null;
    esp = btsLeft = btsRight = brush = false;
    frontAlarm = rearAlarm = false;
    mode = 'DUR';
    speed = '';
    status = reason;
    notifyListeners();
  }

  Future<void> disconnect() async {
    send('DUR');
    _reset('Bağlantı kapatıldı');
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }
}

// ───────────────────────── ANA EKRAN ─────────────────────────
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final link = RobotLink();
  final player = AudioPlayer();
  Timer? _alarmLoop;
  bool _wasAlarm = false;
  int _tab = 0;
  File? _logo;

  @override
  void initState() {
    super.initState();
    link.addListener(_onLink);
    _loadPrefs();
  }

  @override
  void dispose() {
    link.removeListener(_onLink);
    link.dispose();
    _alarmLoop?.cancel();
    player.dispose();
    super.dispose();
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    final path = p.getString('logo');
    final addr = p.getString('addr');
    if (addr != null) link.address = addr;
    if (path != null && File(path).existsSync() && mounted) {
      setState(() => _logo = File(path));
    }
  }

  Future<void> _pickLogo() async {
    final x = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 400);
    if (x == null) return;
    final p = await SharedPreferences.getInstance();
    await p.setString('logo', x.path);
    if (mounted) setState(() => _logo = File(x.path));
  }

  void _onLink() {
    if (!mounted) return;
    setState(() {});
    final a = link.alarm;
    if (a && !_wasAlarm) {
      _beep();
      _alarmLoop?.cancel();
      _alarmLoop = Timer.periodic(const Duration(milliseconds: 1400), (_) {
        link.alarm ? _beep() : _alarmLoop?.cancel();
      });
    } else if (!a && _wasAlarm) {
      _alarmLoop?.cancel();
      player.stop();
    }
    _wasAlarm = a;
  }

  Future<void> _beep() async {
    HapticFeedback.heavyImpact();
    try {
      await player.stop();
      await player.play(AssetSource('tuu_alarm.wav'));
    } catch (_) {
      SystemSound.play(SystemSoundType.alert);
    }
  }

  void _cmd(String c) {
    if (!link.send(c)) {
      HapticFeedback.vibrate();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          backgroundColor: const Color(0xFF991B1B),
          duration: const Duration(seconds: 2),
          content: const Text('Robot bağlı değil — komut gönderilmedi'),
        ));
    }
  }

  void _toggleDrive(String m) => _cmd(link.mode == m ? 'DUR' : m);

  // ── Bağlantı penceresi
  void _openConnect() {
    final ctrl = TextEditingController(text: link.address);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: C.card,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(20, 20, 20, MediaQuery.of(ctx).viewInsets.bottom + 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Robota Bağlan', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
            const SizedBox(height: 12),
            _step('1', 'Telefonun Wi-Fi ayarından robotun ağına bağlanın.'),
            _step('2', 'Adresi kontrol edip "Bağlan"a basın.'),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'ESP32 adresi (IP:port)',
                prefixText: 'ws://',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: C.green, foregroundColor: Colors.black),
                icon: const Icon(Icons.link),
                label: const Text('Bağlan', style: TextStyle(fontWeight: FontWeight.w900)),
                onPressed: () async {
                  Navigator.pop(ctx);
                  final p = await SharedPreferences.getInstance();
                  await p.setString('addr', ctrl.text.trim());
                  link.connect(ctrl.text);
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _step(String n, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(children: [
          CircleAvatar(radius: 10, backgroundColor: C.amber, child: Text(n, style: const TextStyle(color: Colors.black, fontSize: 11, fontWeight: FontWeight.w900))),
          const SizedBox(width: 10),
          Expanded(child: Text(t, style: const TextStyle(fontSize: 13, color: Colors.white70))),
        ]),
      );

  // ── Build
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Column(children: [
            _header(),
            const SizedBox(height: 10),
            _telemetry(),
            const SizedBox(height: 10),
            Expanded(child: _tab == 0 ? _statusTab() : _controlTab()),
            const SizedBox(height: 8),
            _statusBar(),
          ]),
        ),
      ),
    );
  }

  Widget _header() {
    return _Card(
      borderColor: C.amber.withValues(alpha: 0.35),
      child: Column(children: [
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          const Text('CİM ENERJİ', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, letterSpacing: 1)),
          const SizedBox(width: 10),
          GestureDetector(
            onTap: _pickLogo,
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: C.amber, width: 2)),
              child: ClipOval(
                child: _logo != null
                    ? Image.file(_logo!, fit: BoxFit.cover)
                    : CustomPaint(painter: LionPainter()),
              ),
            ),
          ),
          const SizedBox(width: 8),
          const Text('"Aslan"', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: C.amber)),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(
            child: _pill(
              icon: link.connecting ? Icons.hourglass_top : Icons.wifi,
              label: link.connected ? 'Bağlı' : (link.connecting ? 'Bağlanıyor' : 'Bağlan'),
              active: link.connected,
              onTap: link.connected ? link.disconnect : _openConnect,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Row(children: [
              Expanded(child: _tabBtn(0, Icons.dashboard_rounded, 'Durum')),
              const SizedBox(width: 6),
              Expanded(child: _tabBtn(1, Icons.gamepad_rounded, 'Kontrol')),
            ]),
          ),
        ]),
      ]),
    );
  }

  Widget _tabBtn(int i, IconData icon, String label) =>
      _pill(icon: icon, label: label, active: _tab == i, onTap: () => setState(() => _tab = i), small: true);

  Widget _pill({required IconData icon, required String label, required bool active, required VoidCallback onTap, bool small = false}) {
    return Material(
      color: active ? C.green : C.card2,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: active ? Colors.greenAccent : Colors.white24, width: 1.4),
          ),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(icon, size: small ? 16 : 18),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontWeight: FontWeight.w900, fontSize: small ? 12 : 14)),
          ]),
        ),
      ),
    );
  }

  Widget _telemetry() {
    final b = link.battery;
    final t = link.uptime;
    final bc = b == null ? Colors.white38 : (b < 20 ? C.red : (b < 50 ? C.amber : Colors.greenAccent));
    return Row(children: [
      Expanded(child: _tile('Pil Seviyesi', b == null ? '-- %' : '%$b', Icons.battery_charging_full, bc)),
      const SizedBox(width: 10),
      Expanded(
        child: _tile(
          'Çalışma Süresi',
          '${(t ~/ 60).toString().padLeft(2, '0')}:${(t % 60).toString().padLeft(2, '0')}',
          Icons.timer_outlined,
          link.connected ? Colors.greenAccent : Colors.white38,
        ),
      ),
    ]);
  }

  Widget _tile(String title, String value, IconData icon, Color color) => _Card(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
        child: Row(children: [
          Icon(icon, color: color, size: 26),
          const SizedBox(width: 8),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 11, color: Colors.white60, fontWeight: FontWeight.bold)),
            Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
          ]),
        ]),
      );

  Widget _statusBar() => Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 10),
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: (link.connected ? Colors.greenAccent : Colors.redAccent).withValues(alpha: 0.4)),
        ),
        child: Text(
          link.status,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: link.connected ? Colors.greenAccent : Colors.redAccent),
        ),
      );

  // ── Durum sekmesi
  Widget _statusTab() {
    return Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      _Card(
        padding: const EdgeInsets.all(14),
        child: Column(children: [
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            const Text('Robot Anlık Durum', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: C.amber)),
            Text(link.connected ? 'WI-FI CANLI' : 'BAĞLI DEĞİL',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: link.connected ? Colors.greenAccent : Colors.redAccent)),
          ]),
          const Divider(color: C.line, height: 16),
          _row('ESP32', link.esp),
          const SizedBox(height: 8),
          _row('BTS Sol Motor', link.btsLeft),
          const SizedBox(height: 8),
          _row('BTS Sağ Motor', link.btsRight),
          const SizedBox(height: 8),
          _row('Fırça ve Su', link.brush),
        ]),
      ),
      Row(children: [
        Expanded(
          child: _action(
            link.brush ? 'Fırça ve Su\n(Çalışıyor)' : 'Fırça ve Su\nÇalıştır',
            link.brush,
            () => _cmd('FIRCA_SU_BASLAT'),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(child: _action('Fırça ve Su\nDurdur', false, () => _cmd('FIRCA_SU_DURDUR'), danger: true)),
      ]),
      _Card(
        borderColor: link.alarm ? C.red : C.line,
        borderWidth: link.alarm ? 2 : 1,
        child: Row(children: [
          Expanded(child: _laser('Ön Lazer', link.frontAlarm)),
          const SizedBox(width: 10),
          Expanded(child: _laser('Arka Lazer', link.rearAlarm)),
        ]),
      ),
    ]);
  }

  Widget _row(String name, bool on) => Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text('$name  ➔', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: on ? C.green.withValues(alpha: 0.22) : Colors.white10,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: on ? Colors.greenAccent : Colors.white24),
          ),
          child: Text(on ? 'Çalışıyor' : 'Çalışmıyor',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: on ? Colors.greenAccent : Colors.white54)),
        ),
      ]);

  Widget _laser(String title, bool alarm) => AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: alarm ? const Color(0xFFDC2626) : C.card2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: alarm ? Colors.redAccent.shade100 : Colors.white24, width: alarm ? 2.5 : 1),
        ),
        child: Column(children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15)),
          const SizedBox(height: 3),
          Text(
            !link.connected ? 'Bağlantı bekleniyor' : (alarm ? 'ALGILADI! (TÜÜ TÜÜ TÜÜ)' : 'Normal'),
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.bold,
              color: !link.connected ? Colors.white38 : (alarm ? Colors.yellowAccent : Colors.greenAccent),
            ),
          ),
        ]),
      );

  Widget _action(String text, bool active, VoidCallback onTap, {bool danger = false}) => FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: active ? C.green : C.card2,
          foregroundColor: link.connected ? Colors.white : Colors.white38,
          padding: const EdgeInsets.symmetric(vertical: 18),
          side: BorderSide(color: active ? Colors.greenAccent : (danger ? C.red.withValues(alpha: 0.5) : Colors.white24), width: 1.4),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
        onPressed: onTap,
        child: Text(text, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
      );

  // ── Kontrol sekmesi
  Widget _controlTab() {
    final auto = link.mode == 'OTONOM';
    final fw = link.mode == 'ORTAK_ILERI';
    final bw = link.mode == 'ORTAK_GERI';
    return Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      Row(children: [
        Expanded(
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            onPressed: () => _cmd('STOP'),
            child: const Text('STOP', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: Colors.white)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _action(auto ? 'Devam (Aktif)' : 'Devam', auto, () => _cmd('DEVAM_BASLAT')),
        ),
      ]),
      Row(children: [
        Expanded(child: _motorCard('Sol Motor', 'SOL')),
        const SizedBox(width: 10),
        Expanded(child: _motorCard('Sağ Motor', 'SAG')),
      ]),
      _Card(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Column(children: [
          const Text('Ortak Buton', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: Colors.white70)),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: _toggle('İleri', Icons.keyboard_arrow_up_rounded, fw, () => _toggleDrive('ORTAK_ILERI'))),
            const SizedBox(width: 10),
            Expanded(child: _toggle('Geri', Icons.keyboard_arrow_down_rounded, bw, () => _toggleDrive('ORTAK_GERI'))),
          ]),
        ]),
      ),
      Row(children: [
        Expanded(child: _speed('Hız Max', 'MAX')),
        const SizedBox(width: 8),
        Expanded(child: _speed('Hız Orta', 'ORTA')),
        const SizedBox(width: 8),
        Expanded(child: _speed('Hız Düşük', 'DUSUK')),
      ]),
    ]);
  }

  Widget _motorCard(String title, String prefix) => _Card(
        padding: const EdgeInsets.all(8),
        child: Column(children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: C.amber)),
          const SizedBox(height: 4),
          const Text('basılı tut', style: TextStyle(fontSize: 9, color: Colors.white38)),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: HoldButton(
                label: 'İleri',
                icon: Icons.arrow_drop_up_rounded,
                active: link.mode == '${prefix}_ILERI',
                enabled: link.connected,
                onHold: () => link.send('${prefix}_ILERI'),
                onRelease: () => link.send('DUR'),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: HoldButton(
                label: 'Geri',
                icon: Icons.arrow_drop_down_rounded,
                active: link.mode == '${prefix}_GERI',
                enabled: link.connected,
                onHold: () => link.send('${prefix}_GERI'),
                onRelease: () => link.send('DUR'),
              ),
            ),
          ]),
        ]),
      );

  Widget _toggle(String label, IconData icon, bool active, VoidCallback onTap) => FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: active ? C.green : C.card2,
          foregroundColor: link.connected ? Colors.white : Colors.white38,
          padding: const EdgeInsets.symmetric(vertical: 10),
          side: BorderSide(color: active ? Colors.greenAccent : Colors.white24),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
        onPressed: onTap,
        child: Column(children: [
          Icon(icon, size: 26),
          Text(active ? '$label (Aktif)' : label, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 14)),
        ]),
      );

  Widget _speed(String label, String code) {
    final on = link.connected && link.speed == code;
    return FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: on ? C.green : C.card2,
        foregroundColor: link.connected ? Colors.white : Colors.white38,
        padding: const EdgeInsets.symmetric(vertical: 14),
        side: BorderSide(color: on ? Colors.greenAccent : Colors.white24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      onPressed: () => _cmd('HIZ_$code'),
      child: Text(label, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12)),
    );
  }
}

// ───────────────────── BASILI TUTMA BUTONU ─────────────────────
/// Basılıyken 150 ms'de bir komut yollar, bırakınca durdurur.
/// ESP32 tarafı 500 ms komut gelmezse motoru durdurmalı (fail-safe).
class HoldButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final bool active, enabled;
  final VoidCallback onHold, onRelease;
  const HoldButton({
    super.key,
    required this.label,
    required this.icon,
    required this.active,
    required this.enabled,
    required this.onHold,
    required this.onRelease,
  });
  @override
  State<HoldButton> createState() => _HoldButtonState();
}

class _HoldButtonState extends State<HoldButton> {
  Timer? _t;
  bool _down = false;

  void _start() {
    if (!widget.enabled) {
      HapticFeedback.vibrate();
      return;
    }
    setState(() => _down = true);
    widget.onHold();
    _t?.cancel();
    _t = Timer.periodic(const Duration(milliseconds: 150), (_) => widget.onHold());
  }

  void _stop() {
    if (!_down) return;
    _t?.cancel();
    setState(() => _down = false);
    widget.onRelease();
  }

  @override
  void dispose() {
    if (_down) widget.onRelease();
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final on = _down || widget.active;
    return Listener(
      onPointerDown: (_) => _start(),
      onPointerUp: (_) => _stop(),
      onPointerCancel: (_) => _stop(),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: on ? C.green : C.card2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: on ? Colors.greenAccent : Colors.white24),
        ),
        child: Column(children: [
          Icon(widget.icon, size: 24, color: widget.enabled ? (on ? Colors.white : C.amber) : Colors.white24),
          Text(widget.label,
              style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: widget.enabled ? Colors.white : Colors.white38)),
        ]),
      ),
    );
  }
}

// ───────────────────────── KART ─────────────────────────
class _Card extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;
  final Color borderColor;
  final double borderWidth;
  const _Card({
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    this.borderColor = C.line,
    this.borderWidth = 1,
  });
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: padding,
        decoration: BoxDecoration(
          color: C.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: borderColor, width: borderWidth),
        ),
        child: child,
      );
}

// ───────────────────── ASLAN LOGOSU ─────────────────────
class LionPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size s) {
    final w = s.width, h = s.height;
    final c = Offset(w / 2, h / 2);

    // Yele
    canvas.drawCircle(
      c,
      w * 0.48,
      Paint()
        ..shader = const RadialGradient(colors: [Color(0xFFD97706), Color(0xFF78350F), Color(0xFF291103)])
            .createShader(Rect.fromCircle(center: c, radius: w * 0.48)),
    );
    // Kulaklar
    final ear = Paint()..color = const Color(0xFF3B1D08);
    canvas.drawCircle(Offset(w * 0.27, h * 0.24), w * 0.08, ear);
    canvas.drawCircle(Offset(w * 0.73, h * 0.24), w * 0.08, ear);
    // Yüz
    canvas.drawOval(
      Rect.fromCenter(center: Offset(w * 0.5, h * 0.52), width: w * 0.54, height: h * 0.62),
      Paint()
        ..shader = const RadialGradient(colors: [Color(0xFFFCD34D), Color(0xFFD97706)])
            .createShader(Rect.fromLTWH(w * 0.23, h * 0.2, w * 0.54, h * 0.62)),
    );
    // Gözler
    for (final x in [0.38, 0.62]) {
      canvas.drawCircle(Offset(w * x, h * 0.44), w * 0.05, Paint()..color = const Color(0xFF1C0A00));
      canvas.drawCircle(Offset(w * x, h * 0.44), w * 0.03, Paint()..color = C.amber);
      canvas.drawCircle(Offset(w * x, h * 0.44), w * 0.015, Paint()..color = Colors.black);
    }
    // Burun
    final nose = Path()
      ..moveTo(w * 0.43, h * 0.57)
      ..lineTo(w * 0.57, h * 0.57)
      ..lineTo(w * 0.5, h * 0.65)
      ..close();
    canvas.drawPath(nose, Paint()..color = const Color(0xFF2A0E05));
    // Ağız
    final mouth = Paint()
      ..color = const Color(0xFF2A0E05)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      Path()
        ..moveTo(w * 0.5, h * 0.65)
        ..lineTo(w * 0.5, h * 0.70)
        ..moveTo(w * 0.40, h * 0.71)
        ..quadraticBezierTo(w * 0.46, h * 0.74, w * 0.5, h * 0.70)
        ..quadraticBezierTo(w * 0.54, h * 0.74, w * 0.60, h * 0.71),
      mouth,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter old) => false;
}
