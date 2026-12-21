import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';

void main() => runApp(MaterialApp(theme: ThemeData.dark(), home: const Tela()));

class Tela extends StatefulWidget {
  const Tela({super.key});
  @override
  State<Tela> createState() => _TelaState();
}

class _TelaState extends State<Tela> {
  final voz = FlutterTts();
  StreamSubscription<Position>? gps;
  Timer? relogio;
  Position? anterior;
  DateTime? inicio, ultimoFix, ultimaBusca;
  File? arquivo;
  List vias = [];
  double? latCentro, lonCentro;
  bool buscando = false, acima = false;
  int? kmh, limite;
  int maxima = 0, excessos = 0;
  double distancia = 0;
  String via = 'Toque em Iniciar antes de sair';

  // Limites corrigidos pelo usuário, por trecho e sentido
  Map<String, int> correcoes = {};
  String? trecho;
  Object? ultimoId;
  bool ultimoSentido = true;

  @override
  void initState() {
    super.initState();
    carregarCorrecoes();
  }

  Future<File> arquivoCorrecoes() async =>
      File('${(await getApplicationDocumentsDirectory()).path}/correcoes.json');

  Future<void> carregarCorrecoes() async {
    final f = await arquivoCorrecoes();
    if (await f.exists()) {
      correcoes = Map<String, int>.from(jsonDecode(await f.readAsString()));
    }
  }

  Future<void> corrigir() async {
    final chave = trecho;
    if (chave == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Nenhuma via identificada ainda')));
      return;
    }
    // Botões grandes, e a janela fecha sozinha se ninguém tocar
    Timer? fechar;
    final valor = await showDialog<int>(
      context: context,
      builder: (c) {
        fechar ??= Timer(const Duration(seconds: 8), () {
          if (c.mounted) Navigator.pop(c);
        });
        Widget botao(int n, String texto) => SizedBox(
              width: 96,
              height: 72,
              child: FilledButton(
                onPressed: () => Navigator.pop(c, n),
                child: Text(texto, style: const TextStyle(fontSize: 24)),
              ),
            );
        return Dialog(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
              for (final n in [30, 40, 50, 60, 70, 80, 90, 100, 110]) botao(n, '$n'),
              botao(0, 'Mapa'),
            ]),
          ),
        );
      },
    );
    fechar?.cancel();
    if (valor == null) return;
    if (valor == 0) {
      correcoes.remove(chave);
    } else {
      correcoes[chave] = valor;
    }
    await (await arquivoCorrecoes()).writeAsString(jsonEncode(correcoes));
    if (mounted && trecho == chave) setState(() => limite = valor == 0 ? null : valor);
  }

  Future<void> iniciar() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      setState(() => via = 'Ligue a localização do celular');
      return;
    }
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
    if (p == LocationPermission.denied || p == LocationPermission.deniedForever) {
      setState(() => via = 'Permita o acesso à localização');
      return;
    }
    await Permission.notification.request();
    await voz.setLanguage('pt-BR');

    final pasta = await getApplicationDocumentsDirectory();
    inicio = DateTime.now();
    arquivo = File('${pasta.path}/viagem_${inicio!.millisecondsSinceEpoch}.csv');
    arquivo!.writeAsStringSync('horario;lat;lon;kmh;limite;via;limite_manual\n');
    anterior = null;
    trecho = null;
    distancia = 0;
    maxima = 0;
    excessos = 0;
    acima = false;
    via = 'Procurando GPS...';

    gps = Geolocator.getPositionStream(
      locationSettings: AndroidSettings(
        accuracy: LocationAccuracy.best,
        intervalDuration: const Duration(seconds: 1),
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Viagem em andamento',
          notificationText: 'Monitorando velocidade e localização',
          enableWakeLock: true,
          setOngoing: true,
        ),
      ),
    ).listen(posicao, onError: (e) => setState(() => via = 'Erro de GPS'));

    relogio = Timer.periodic(const Duration(seconds: 1), (_) {
      if (ultimoFix != null && DateTime.now().difference(ultimoFix!).inSeconds > 5) {
        kmh = null;
        limite = null;
        acima = false;
      }
      setState(() {});
    });
    setState(() {});
  }

  void parar() {
    gps?.cancel();
    relogio?.cancel();
    setState(() {
      gps = null;
      kmh = null;
      limite = null;
      acima = false;
      via = 'Viagem encerrada';
    });
  }

  Future<void> buscarVias(Position p) async {
    final agora = DateTime.now();
    if (buscando || (ultimaBusca != null && agora.difference(ultimaBusca!).inSeconds < 15)) return;
    if (latCentro != null &&
        Geolocator.distanceBetween(latCentro!, lonCentro!, p.latitude, p.longitude) < 300) return;
    buscando = true;
    ultimaBusca = agora;
    final q = '[out:json][timeout:10];way(around:600,${p.latitude},${p.longitude})'
        '[highway~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|service)(_link)?\$"];out tags geom;';
    try {
      final r = await http.post(
        Uri.parse('https://overpass-api.de/api/interpreter'),
        headers: {'User-Agent': 'VelocimetroFrota/0.1 (prototipo)'},
        body: {'data': q},
      ).timeout(const Duration(seconds: 12));
      if (r.statusCode == 200) {
        vias = jsonDecode(utf8.decode(r.bodyBytes))['elements'];
        latCentro = p.latitude;
        lonCentro = p.longitude;
      }
    } catch (_) {
      // Sem internet: tenta de novo na próxima posição
    }
    buscando = false;
  }

  // Via mais próxima, preferindo a que segue a mesma direção do carro
  (Map?, bool?) acharVia(Position p, double? rumo) {
    Map? trechoAchado;
    bool? frente;
    var melhor = double.infinity;
    final k = 111320 * cos(p.latitude * pi / 180);
    for (final v in vias) {
      final g = v['geometry'] as List;
      for (var i = 1; i < g.length; i++) {
        final ax = (g[i - 1]['lon'] - p.longitude) * k;
        final ay = (g[i - 1]['lat'] - p.latitude) * 110540;
        final dx = (g[i]['lon'] - g[i - 1]['lon']) * k;
        final dy = (g[i]['lat'] - g[i - 1]['lat']) * 110540;
        final len = dx * dx + dy * dy;
        final t = len == 0 ? 0.0 : (-(ax * dx + ay * dy) / len).clamp(0.0, 1.0);
        final x = ax + t * dx, y = ay + t * dy;
        var nota = sqrt(x * x + y * y);
        if (nota > 25) continue;
        bool? sentido;
        if (rumo != null) {
          final ang = atan2(dx, dy) * 180 / pi;
          final dif = (((rumo - ang + 540) % 360) - 180).abs();
          sentido = dif < 90;
          nota += min(dif, 180 - dif) / 3;
        }
        if (nota < melhor) {
          melhor = nota;
          trechoAchado = v as Map;
          frente = sentido;
        }
      }
    }
    return (trechoAchado, frente);
  }

  int? lerLimite(Map? t, bool? frente) {
    if (t == null) return null;
    String? s = t['maxspeed'];
    final String? f = t['maxspeed:forward'], b = t['maxspeed:backward'];
    if (frente == true && f != null) s = f;
    if (frente == false && b != null) s = b;
    if (s == null && f == b) s = f;
    final m = RegExp(r'^(\d+)( mph)?$').firstMatch(s ?? '');
    if (m == null) return null;
    final n = int.parse(m[1]!);
    return m[2] == null ? n : (n * 1.609344).round();
  }

  void posicao(Position p) {
    if (p.accuracy > 30) {
      setState(() => via = 'Sinal de GPS fraco');
      return;
    }
    ultimoFix = DateTime.now();
    final v = (p.speed * 3.6).round();
    final ant = anterior;
    if (ant != null && v > 3 && p.timestamp.difference(ant.timestamp).inSeconds < 10) {
      distancia += Geolocator.distanceBetween(ant.latitude, ant.longitude, p.latitude, p.longitude);
    }
    anterior = p;

    buscarVias(p);
    final (achado, frente) = acharVia(p, v > 8 ? p.heading : null);
    final Map? tags = achado?['tags'];
    final Object? id = achado?['id'];
    // Parado o GPS não informa a direção, então mantém o último sentido
    if (frente != null) {
      ultimoSentido = frente;
    } else if (id != ultimoId) {
      ultimoSentido = true;
    }
    ultimoId = id;
    trecho = id == null ? null : '$id:${ultimoSentido ? 'ida' : 'volta'}';
    final manual = correcoes[trecho];
    final lim = manual ?? lerLimite(tags, frente);
    final String nome = tags?['name'] ?? tags?['ref'] ?? 'Via não identificada';

    final excesso = lim != null && v > lim + 3;
    if (excesso && !acima) {
      excessos++;
      voz.speak('Atenção, limite de $lim');
    }

    arquivo?.writeAsStringSync(
      '${p.timestamp.toIso8601String()};${p.latitude};${p.longitude};$v;${lim ?? ''};"${nome.replaceAll('"', '""')}";${manual != null ? 'sim' : ''}\n',
      mode: FileMode.append,
    );

    setState(() {
      kmh = v;
      limite = lim;
      via = nome;
      acima = excesso;
      maxima = max(maxima, v);
    });
  }

  Future<void> exportar() async {
    await SharePlus.instance.share(ShareParams(files: [XFile(arquivo!.path)]));
  }

  @override
  void dispose() {
    gps?.cancel();
    relogio?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final minutos = inicio == null ? 0 : DateTime.now().difference(inicio!).inMinutes;
    return Scaffold(
      backgroundColor: acima ? Colors.red.shade900 : Colors.black,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(children: [
              Text('${kmh ?? '--'}', style: const TextStyle(fontSize: 140, fontWeight: FontWeight.bold)),
              const Text('km/h'),
              const SizedBox(height: 16),
              GestureDetector(
                onTap: corrigir,
                child: Container(
                width: 120,
                height: 120,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.red, width: 12),
                ),
                child: Text('${limite ?? '?'}',
                    style: const TextStyle(fontSize: 44, color: Colors.black, fontWeight: FontWeight.bold)),
              )),
              const Text('Toque na placa para corrigir', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 16),
              Text(via, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              Text('Distância: ${(distancia / 1000).toStringAsFixed(1)} km   Máxima: $maxima'),
              Text('Tempo: $minutos min   Excessos: $excessos'),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: gps == null ? iniciar : parar,
                child: Text(gps == null ? 'Iniciar' : 'Parar'),
              ),
              TextButton(
                onPressed: arquivo == null ? null : exportar,
                child: const Text('Exportar viagem (CSV)'),
              ),
              const Text('A placa na via sempre vale. Mapa © colaboradores do OpenStreetMap.',
                  textAlign: TextAlign.center, style: TextStyle(fontSize: 11)),
            ]),
          ),
        ),
      ),
    );
  }
}
