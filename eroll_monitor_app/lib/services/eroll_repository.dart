import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/state_status.dart';

class ErollRepository {
  static const String _collection = 'eroll_monitor';
  static const String _latestDoc = 'latest';
  static const String _eventsSubcollection = 'events';
  static const String _localAssetPath = 'assets/initial_snapshot.json';
  static const String _localEventsKey = 'local_monitor_events';
  static const String _cachedLiveSnapshotKey = 'cached_live_device_snapshot';

  final bool firebaseReady;

  const ErollRepository({required this.firebaseReady});

  Future<MonitorSnapshot> loadLocalFallback() async {
    final prefs = await SharedPreferences.getInstance();
    final cachedRaw = prefs.getString(_cachedLiveSnapshotKey);
    if (cachedRaw != null && cachedRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(cachedRaw) as Map<String, dynamic>;
        final snap = MonitorSnapshot.fromJson(
          decoded,
          isFromCloud: false,
          isFromLiveDeviceCheck: true,
        );
        // Ignore obviously corrupted cached snapshots (0 live states).
        if (snap.dataHasComeCount > 0 || snap.totalStates == 0) {
          return snap;
        }
        await prefs.remove(_cachedLiveSnapshotKey);
      } catch (_) {
        // Fall through to bundled asset.
      }
    }

    final raw = await rootBundle.loadString(_localAssetPath);
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return MonitorSnapshot.fromJson(decoded, isFromCloud: false);
  }

  Future<void> saveLocalLiveSnapshot(MonitorSnapshot snapshot) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_cachedLiveSnapshotKey, jsonEncode(snapshot.toJson()));
  }

  Stream<MonitorSnapshot> watchLatestSnapshot() async* {
    if (!firebaseReady) {
      yield await loadLocalFallback();
      return;
    }

    final docRef = FirebaseFirestore.instance.collection(_collection).doc(_latestDoc);
    await for (final snap in docRef.snapshots()) {
      final data = snap.data();
      if (snap.exists && data != null) {
        yield MonitorSnapshot.fromJson(data, isFromCloud: true);
      } else {
        yield await loadLocalFallback();
      }
    }
  }

  Future<MonitorSnapshot> fetchLatestOnce({bool forceServer = false}) async {
    if (!firebaseReady) {
      return loadLocalFallback();
    }

    final doc = await FirebaseFirestore.instance
        .collection(_collection)
        .doc(_latestDoc)
        .get(GetOptions(source: forceServer ? Source.server : Source.serverAndCache));

    final data = doc.data();
    if (doc.exists && data != null) {
      return MonitorSnapshot.fromJson(data, isFromCloud: true);
    }
    return loadLocalFallback();
  }

  Future<void> saveLocalEvent(MonitorEvent event) async {
    final prefs = await SharedPreferences.getInstance();
    final existingRaw = prefs.getString(_localEventsKey);
    final list = <Map<String, dynamic>>[];
    if (existingRaw != null && existingRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(existingRaw) as List<dynamic>;
        list.addAll(decoded.whereType<Map<String, dynamic>>());
      } catch (_) {}
    }
    list.insert(0, event.toJson());
    if (list.length > 30) {
      list.removeRange(30, list.length);
    }
    await prefs.setString(_localEventsKey, jsonEncode(list));
  }

  Future<List<MonitorEvent>> fetchRecentEvents({int limit = 25}) async {
    final combined = <MonitorEvent>[];

    if (firebaseReady) {
      try {
        final query = await FirebaseFirestore.instance
            .collection(_collection)
            .doc(_latestDoc)
            .collection(_eventsSubcollection)
            .orderBy('timestamp', descending: true)
            .limit(limit)
            .get();

        combined.addAll(query.docs.map((d) => MonitorEvent.fromJson(d.data())));
      } catch (_) {
        // Still return local events if offline.
      }
    }

    final prefs = await SharedPreferences.getInstance();
    final localRaw = prefs.getString(_localEventsKey);
    if (localRaw != null && localRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(localRaw) as List<dynamic>;
        combined.addAll(
          decoded
              .whereType<Map<String, dynamic>>()
              .map(MonitorEvent.fromJson),
        );
      } catch (_) {}
    }

    combined.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return combined.take(limit).toList();
  }
}
