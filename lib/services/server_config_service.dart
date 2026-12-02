import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class ServerConfigService {
  ServerConfigService._();
  static final ServerConfigService instance = ServerConfigService._();

  static const MethodChannel _channel =
      MethodChannel('com.example.patient_watch/image_compressor');

  String activeIp = '100.97.64.92';
  String knownLanIp = '';
  String knownTailscaleIp = '';

  String get httpBaseUrl => 'http://$activeIp:8000';
  String get wsUrl => 'ws://$activeIp:8765';

  Future<String?> loadSavedIp() async {
    try {
      final saved = await _channel.invokeMethod<String>('getSavedServerIp');
      if (saved != null && saved.trim().isNotEmpty) {
        activeIp = saved.trim();
        return activeIp;
      }
    } catch (_) {
      // Safe fallback on non-Android platforms or unit tests
    }
    return null;
  }

  Future<void> saveIp(String ip) async {
    final cleaned = ip.trim();
    if (cleaned.isEmpty) return;
    activeIp = cleaned;
    try {
      await _channel.invokeMethod('saveServerIp', {'ip': cleaned});
    } catch (_) {
      // Safe fallback when MethodChannel unavailable
    }
  }

  Future<void> refreshFromCloud({Duration timeout = const Duration(seconds: 2)}) async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('system_config')
          .doc('backend_endpoint')
          .get()
          .timeout(timeout);
      final data = doc.data();
      if (data != null) {
        final lan = (data['lan_ip'] as String?)?.trim() ?? '';
        final ts = (data['tailscale_ip'] as String?)?.trim() ?? '';
        if (lan.isNotEmpty) knownLanIp = lan;
        if (ts.isNotEmpty) knownTailscaleIp = ts;
      }
    } catch (e) {
      debugPrint('[ServerConfig] Cloud endpoint lookup skipped: $e');
    }
  }

  Future<String?> discoverViaUdp({Duration timeout = const Duration(milliseconds: 900)}) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      final completer = Completer<String?>();
      final sub = socket.listen((event) {
        if (event == RawSocketEvent.read && !completer.isCompleted) {
          final dg = socket?.receive();
          if (dg == null) return;
          try {
            final msg = utf8.decode(dg.data);
            final jsonMap = jsonDecode(msg) as Map<String, dynamic>;
            if (jsonMap['service'] == 'patientwatch-backend') {
              final lan = (jsonMap['lan_ip'] as String?)?.trim() ?? '';
              final ts = (jsonMap['tailscale_ip'] as String?)?.trim() ?? '';
              if (lan.isNotEmpty) knownLanIp = lan;
              if (ts.isNotEmpty) knownTailscaleIp = ts;
              final found = ts.isNotEmpty ? ts : (lan.isNotEmpty ? lan : dg.address.address);
              completer.complete(found);
            }
          } catch (_) {}
        }
      });

      final payload = utf8.encode('PATIENTWATCH_DISCOVER');
      socket.send(payload, InternetAddress('255.255.255.255'), 8766);

      final result = await completer.future.timeout(timeout, onTimeout: () => null);
      await sub.cancel();
      return result;
    } catch (e) {
      debugPrint('[ServerConfig] UDP discovery error: $e');
      return null;
    } finally {
      try {
        socket?.close();
      } catch (_) {}
    }
  }

  Future<bool> probeHealth(
    String ip, {
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    if (ip.trim().isEmpty) return false;
    final client = http.Client();
    try {
      final resp = await client
          .get(Uri.parse('http://${ip.trim()}:8000/health'))
          .timeout(timeout);
      if (resp.statusCode == 200) {
        return resp.body.contains('patientwatch-backend');
      }
    } catch (_) {
    } finally {
      client.close();
    }
    return false;
  }

  Future<void> fetchServerInfo(String ip) async {
    if (ip.trim().isEmpty) return;
    final client = http.Client();
    try {
      final resp = await client
          .get(Uri.parse('http://${ip.trim()}:8000/server-info'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (data is Map) {
          final lan = (data['lan_ip'] as String?)?.trim() ?? '';
          final ts = (data['tailscale_ip'] as String?)?.trim() ?? '';
          if (lan.isNotEmpty) knownLanIp = lan;
          if (ts.isNotEmpty) knownTailscaleIp = ts;
        }
      }
    } catch (_) {
    } finally {
      client.close();
    }
  }

  Future<String?> resolveReachableIp({
    String? preferredIp,
    bool allowFallbackScan = true,
  }) async {
    final saved = await loadSavedIp();
    final trimmedPref = preferredIp?.trim() ?? '';

    if (trimmedPref.isNotEmpty) {
      if (await probeHealth(trimmedPref)) {
        await saveIp(trimmedPref);
        await fetchServerInfo(trimmedPref);
        return activeIp;
      }
    }

    if (!allowFallbackScan) return null;

    await Future.wait([
      refreshFromCloud(),
      discoverViaUdp(),
    ]);

    final candidates = <String>[];
    void addCand(String? ip) {
      final cleaned = ip?.trim() ?? '';
      if (cleaned.isNotEmpty &&
          cleaned != trimmedPref &&
          !candidates.contains(cleaned)) {
        candidates.add(cleaned);
      }
    }

    addCand(saved);
    addCand(knownTailscaleIp);
    addCand(knownLanIp);
    addCand('100.97.64.92');
    addCand('127.0.0.1');
    addCand('10.0.2.2');

    if (candidates.isEmpty) return null;

    final results = await Future.wait(
      candidates.map((ip) async => MapEntry(ip, await probeHealth(ip))),
    );

    for (final entry in results) {
      if (entry.value) {
        await saveIp(entry.key);
        await fetchServerInfo(entry.key);
        return entry.key;
      }
    }
    return null;
  }
}
