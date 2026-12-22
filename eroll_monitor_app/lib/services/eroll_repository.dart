import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/services.dart';

import '../models/state_status.dart';

class ErollRepository {
  static const String _collection = 'eroll_monitor';
  static const String _latestDoc = 'latest';
  static const String _eventsSubcollection = 'events';
  static const String _localAssetPath = 'assets/initial_snapshot.json';

  final bool firebaseReady;

  const ErollRepository({required this.firebaseReady});

  Future<MonitorSnapshot> loadLocalFallback() async {
    final raw = await rootBundle.loadString(_localAssetPath);
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return MonitorSnapshot.fromJson(decoded, isFromCloud: false);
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

  Future<MonitorSnapshot> fetchLatestOnce() async {
    if (!firebaseReady) {
      return loadLocalFallback();
    }

    final doc = await FirebaseFirestore.instance
        .collection(_collection)
        .doc(_latestDoc)
        .get(const GetOptions(source: Source.serverAndCache));

    final data = doc.data();
    if (doc.exists && data != null) {
      return MonitorSnapshot.fromJson(data, isFromCloud: true);
    }
    return loadLocalFallback();
  }

  Future<List<MonitorEvent>> fetchRecentEvents({int limit = 20}) async {
    if (!firebaseReady) return const [];

    final query = await FirebaseFirestore.instance
        .collection(_collection)
        .doc(_latestDoc)
        .collection(_eventsSubcollection)
        .orderBy('timestamp', descending: true)
        .limit(limit)
        .get();

    return query.docs.map((d) => MonitorEvent.fromJson(d.data())).toList();
  }
}
