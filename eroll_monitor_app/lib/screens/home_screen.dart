import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/state_status.dart';
import '../services/eroll_repository.dart';
import '../services/live_eci_checker.dart';
import '../services/notification_service.dart';

enum _StateFilter { all, live, pending, newlyLive }

class HomeScreen extends StatefulWidget {
  final ErollRepository repository;
  final NotificationService notificationService;

  const HomeScreen({
    super.key,
    required this.repository,
    required this.notificationService,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  _StateFilter _filter = _StateFilter.all;
  String _searchQuery = '';

  MonitorSnapshot? _manualSnapshot;
  MonitorSnapshot? _latestKnownSnapshot;
  LiveEciWebChecker? _liveChecker;
  LiveCheckProgress? _liveProgress;
  bool _checkingLive = false;
  bool _syncingCloud = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncUnreadBadge();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _liveChecker?.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncUnreadBadge();
    }
  }

  Future<void> _syncUnreadBadge() async {
    await widget.notificationService.refreshUnreadFromStorage();
    if (!widget.repository.firebaseReady) return;
    try {
      final events = await widget.repository.fetchRecentEvents(limit: 25);
      final cloudTimestamps = events
          .where((e) => e.source != 'device')
          .map((e) => e.timestamp)
          .toList();
      await widget.notificationService.syncUnreadWithCloudEvents(cloudTimestamps);
    } catch (_) {
      // Offline — keep locally stored unread badge count.
    }
  }

  Future<void> _syncFromCloud() async {
    if (_syncingCloud) return;
    setState(() => _syncingCloud = true);
    try {
      final latest = await widget.repository.fetchLatestOnce(forceServer: true);
      await _syncUnreadBadge();
      if (mounted) {
        setState(() => _manualSnapshot = latest);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              latest.isFromCloud
                  ? 'Synced cloud data (${latest.dataHasComeCount} live, ${latest.dataHasNotComeCount} pending).'
                  : 'Loaded saved snapshot (${latest.dataHasComeCount} live, ${latest.dataHasNotComeCount} pending).',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Cloud sync failed: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _syncingCloud = false);
      }
    }
  }

  void _startLiveCheck() {
    if (_checkingLive) return;

    _liveChecker?.dispose();
    final checker = LiveEciWebChecker(
      onProgress: (progress) {
        if (!mounted) return;
        setState(() => _liveProgress = progress);
      },
      onComplete: (freshSnapshot) async {
        await _handleLiveCheckComplete(freshSnapshot);
      },
      onError: (error) {
        if (!mounted) return;
        setState(() {
          _checkingLive = false;
          _liveProgress = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 8),
            content: Text(error),
          ),
        );
      },
    );

    setState(() {
      _liveChecker = checker;
      _checkingLive = true;
      _liveProgress = const LiveCheckProgress(message: 'Starting live ECI check...');
    });
    checker.start();
  }

  Future<void> _handleLiveCheckComplete(MonitorSnapshot fresh) async {
    final prev = _manualSnapshot ?? _latestKnownSnapshot;
    final prevMap = <String, StateStatus>{
      for (final s in (prev?.results ?? const <StateStatus>[])) s.stateCode: s,
    };

    // Sanity guard: never accept a bogus 0-live result when previous valid snapshot had live states.
    if (fresh.dataHasComeCount == 0 && (prev?.dataHasComeCount ?? 0) >= 5) {
      if (!mounted) return;
      setState(() {
        _checkingLive = false;
        _liveProgress = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Live check returned 0 live states — ignored to protect existing data. Please try Sync from Cloud or retry.',
          ),
        ),
      );
      return;
    }

    final newlyLive = <StateStatus>[];
    final newRolls = <StateStatus>[];
    final mergedResults = <StateStatus>[];

    for (final cur in fresh.results) {
      final old = prevMap[cur.stateCode];
      if (cur.error.isNotEmpty && old != null) {
        mergedResults.add(old);
        continue;
      }
      mergedResults.add(cur);

      if (old != null) {
        if (!old.isLive && cur.isLive) {
          newlyLive.add(cur);
        } else if (old.isLive && cur.isLive) {
          final oldRolls = old.rollTypes
              .split(';')
              .map((x) => x.trim())
              .where((x) => x.isNotEmpty)
              .toSet();
          final curRolls = cur.rollTypes
              .split(';')
              .map((x) => x.trim())
              .where((x) => x.isNotEmpty)
              .toSet();
          if (curRolls.difference(oldRolls).isNotEmpty) {
            newRolls.add(cur);
          }
        }
      }
    }

    final liveCount = mergedResults.where((r) => r.isLive).length;
    final pendingCount = mergedResults.length - liveCount;
    final updatedSnapshot = MonitorSnapshot(
      checkedAt: fresh.checkedAt,
      url: fresh.url,
      year: fresh.year,
      totalStates: mergedResults.length,
      dataHasComeCount: liveCount,
      dataHasNotComeCount: pendingCount,
      newlyLiveCodes: newlyLive.map((s) => s.stateCode).toList(),
      results: mergedResults..sort((a, b) => a.stateName.compareTo(b.stateName)),
      isFromCloud: false,
      isFromLiveDeviceCheck: true,
    );

    await widget.repository.saveLocalLiveSnapshot(updatedSnapshot);

    if (newlyLive.isNotEmpty || newRolls.isNotEmpty) {
      final changeCount = newlyLive.length + newRolls.length;
      final title = newlyLive.isNotEmpty
          ? (newlyLive.length == 1
              ? 'ECI Data LIVE (${updatedSnapshot.year}): ${newlyLive.first.stateName}'
              : 'ECI Data LIVE (${updatedSnapshot.year}): ${newlyLive.length} new states!')
          : 'ECI Roll Update (${updatedSnapshot.year})';
      final bodyParts = <String>[];
      if (newlyLive.isNotEmpty) {
        bodyParts.add('New LIVE: ${newlyLive.map((s) => s.stateName).join(", ")}');
      }
      if (newRolls.isNotEmpty) {
        bodyParts.add('New roll type: ${newRolls.map((s) => s.stateName).join(", ")}');
      }
      bodyParts.add('Pending remaining: $pendingCount state(s)');
      final body = bodyParts.join('\n');

      await widget.repository.saveLocalEvent(
        MonitorEvent(
          timestamp: updatedSnapshot.checkedAt,
          title: title,
          body: body,
          year: updatedSnapshot.year,
          source: 'device',
        ),
      );
      final badgeCount =
          await widget.notificationService.incrementUnread(by: changeCount);
      await widget.notificationService.showLocalAlert(
        title: title,
        body: body,
        badgeNumber: badgeCount,
      );
    }

    if (!mounted) return;
    setState(() {
      _checkingLive = false;
      _liveProgress = null;
      _manualSnapshot = updatedSnapshot;
      _latestKnownSnapshot = updatedSnapshot;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          newlyLive.isNotEmpty
              ? 'Live check done! ${newlyLive.length} new state(s) LIVE!'
              : 'Live check done: $liveCount live, $pendingCount pending (no new changes).',
        ),
      ),
    );
  }

  Future<void> _showEventsSheet() async {
    final eventsFuture = widget.repository.fetchRecentEvents();

    // Clear unread badge once user views Notification History.
    eventsFuture.then((events) {
      final latestCloudTs = events
          .where((e) => e.source != 'device')
          .map((e) => e.timestamp)
          .fold<String?>(null, (best, cur) {
        if (best == null) return cur;
        return cur.compareTo(best) > 0 ? cur : best;
      });
      widget.notificationService.markAllRead(latestEventTimestamp: latestCloudTs);
    }).catchError((_) {
      widget.notificationService.markAllRead();
    });

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.35,
          maxChildSize: 0.9,
          builder: (context, scrollController) {
            return FutureBuilder<List<MonitorEvent>>(
              future: eventsFuture,
              builder: (context, snapshot) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Notification History',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        widget.repository.firebaseReady
                            ? 'Topic: ${NotificationService.topic} (${widget.notificationService.isSubscribed ? "Subscribed" : "Permission needed"})'
                            : 'Connect Firebase (google-services.json) to enable live push alerts.',
                        style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
                      ),
                      const SizedBox(height: 10),
                      if (_latestKnownSnapshot != null)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF4F6FA),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.grey.shade300),
                          ),
                          child: Text(
                            'Latest cloud check: ${_latestKnownSnapshot!.checkedAtDateTime != null ? DateFormat("dd MMM yyyy, hh:mm a").format(_latestKnownSnapshot!.checkedAtDateTime!) : _latestKnownSnapshot!.checkedAt}  •  '
                            '${_latestKnownSnapshot!.dataHasComeCount} live, ${_latestKnownSnapshot!.dataHasNotComeCount} pending',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                          ),
                        ),
                      const SizedBox(height: 12),
                      if (snapshot.connectionState == ConnectionState.waiting)
                        const Expanded(child: Center(child: CircularProgressIndicator()))
                      else if (snapshot.hasError)
                        Expanded(
                          child: Center(
                            child: Text('Could not load events: ${snapshot.error}'),
                          ),
                        )
                      else if ((snapshot.data ?? const []).isEmpty)
                        Expanded(
                          child: Center(
                            child: Text(
                              'No state changes recorded yet.\nAlerts will show up here when a pending state goes live.',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.grey.shade700),
                            ),
                          ),
                        )
                      else
                        Expanded(
                          child: ListView.separated(
                            controller: scrollController,
                            itemCount: snapshot.data!.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 10),
                            itemBuilder: (context, index) {
                              final ev = snapshot.data![index];
                              final formattedTime = ev.dateTime != null
                                  ? DateFormat('dd MMM yyyy, hh:mm a').format(ev.dateTime!)
                                  : ev.timestamp;
                              return Card(
                                elevation: 0,
                                color: ev.source == 'device'
                                    ? const Color(0xFFE8F5E9)
                                    : Colors.indigo.shade50,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              ev.title,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                                fontSize: 15,
                                              ),
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.white,
                                              borderRadius: BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              ev.source == 'device'
                                                  ? 'LIVE CHECK'
                                                  : (ev.source == 'test' ? 'TEST ALERT' : 'CLOUD'),
                                              style: const TextStyle(
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(ev.body, style: const TextStyle(fontSize: 13)),
                                      const SizedBox(height: 6),
                                      Text(
                                        formattedTime,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Colors.grey.shade700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  List<StateStatus> _applyFilters(MonitorSnapshot snapshot) {
    final query = _searchQuery.trim().toLowerCase();
    return snapshot.results.where((state) {
      if (_filter == _StateFilter.live && !state.isLive) return false;
      if (_filter == _StateFilter.pending && state.isLive) return false;
      if (_filter == _StateFilter.newlyLive &&
          !snapshot.newlyLiveCodes.contains(state.stateCode)) {
        return false;
      }
      if (query.isNotEmpty) {
        final matchesName = state.stateName.toLowerCase().contains(query);
        final matchesCode = state.stateCode.toLowerCase().contains(query);
        return matchesName || matchesCode;
      }
      return true;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F6FA),
      appBar: AppBar(
        backgroundColor: const Color(0xFF1A237E),
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'ECI Roll Monitor',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 19),
            ),
            Text(
              'Electoral Roll Status Tracker',
              style: TextStyle(fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: widget.notificationService.unreadCount,
            builder: (context, count, _) {
              return IconButton(
                tooltip: 'Notification history',
                onPressed: _showEventsSheet,
                icon: Badge.count(
                  count: count,
                  isLabelVisible: count > 0,
                  backgroundColor: Colors.redAccent,
                  textColor: Colors.white,
                  child: Icon(
                    count > 0 || widget.notificationService.isSubscribed
                        ? Icons.notifications_active
                        : Icons.notifications_outlined,
                  ),
                ),
              );
            },
          ),
          IconButton(
            tooltip: 'Check ECI live now',
            onPressed: _checkingLive ? null : _startLiveCheck,
            icon: _checkingLive
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.refresh),
          ),
          PopupMenuButton<String>(
            tooltip: 'More options',
            onSelected: (value) {
              if (value == 'live') {
                _startLiveCheck();
              } else if (value == 'cloud') {
                _syncFromCloud();
              }
            },
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'live',
                child: Row(
                  children: [
                    Icon(Icons.travel_explore, size: 18),
                    SizedBox(width: 8),
                    Text('Check ECI Live Now'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'cloud',
                child: Row(
                  children: [
                    Icon(Icons.cloud_sync, size: 18),
                    SizedBox(width: 8),
                    Text('Sync from Cloud'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
              if (_checkingLive && _liveProgress != null)
                Material(
                  color: const Color(0xFFE8EAF6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LinearProgressIndicator(
                        value: _liveProgress!.fraction,
                        minHeight: 3,
                        backgroundColor: const Color(0xFFC5CAE9),
                        color: const Color(0xFF1A237E),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.travel_explore,
                              size: 16,
                              color: Color(0xFF1A237E),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _liveProgress!.message,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF1A237E),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: StreamBuilder<MonitorSnapshot>(
                  stream: widget.repository.watchLatestSnapshot(),
                  builder: (context, streamSnap) {
                    if (streamSnap.data != null) {
                      _latestKnownSnapshot = streamSnap.data;
                      // If cloud data is newer than a manual phone check, automatically show the newer cloud data.
                      final manualDt = _manualSnapshot?.checkedAtDateTime;
                      final cloudDt = streamSnap.data!.checkedAtDateTime;
                      if (_manualSnapshot != null &&
                          cloudDt != null &&
                          (manualDt == null || cloudDt.isAfter(manualDt))) {
                        _manualSnapshot = null;
                      }
                    }
                    final data = _manualSnapshot ?? streamSnap.data;

                    if (streamSnap.connectionState == ConnectionState.waiting &&
                        data == null) {
                      return const Center(child: CircularProgressIndicator());
                    }

                    if (data == null) {
                      return Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            streamSnap.hasError
                                ? 'Failed to load data: ${streamSnap.error}'
                                : 'No snapshot available.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      );
                    }

                    final filtered = _applyFilters(data);
                    final checkedLabel = data.checkedAtDateTime != null
                        ? DateFormat('dd MMM yyyy, hh:mm a')
                            .format(data.checkedAtDateTime!)
                        : data.checkedAt;

                    return RefreshIndicator(
                      onRefresh: () async {
                        _startLiveCheck();
                        await _syncUnreadBadge();
                      },
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
                        children: [
                          _SourceBanner(
                            isCloud: data.isFromCloud,
                            isLiveDeviceCheck: data.isFromLiveDeviceCheck,
                            year: data.year,
                            checkedLabel: checkedLabel,
                            alertsActive: widget.notificationService.isSubscribed,
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: _SummaryCard(
                                  label: 'Total States',
                                  value: data.totalStates.toString(),
                                  color: const Color(0xFF283593),
                                  icon: Icons.public,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: _SummaryCard(
                                  label: 'Data Come',
                                  value: data.dataHasComeCount.toString(),
                                  color: const Color(0xFF1B8A5A),
                                  icon: Icons.check_circle_outline,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: _SummaryCard(
                                  label: 'Pending',
                                  value: data.dataHasNotComeCount.toString(),
                                  color: const Color(0xFFD97706),
                                  icon: Icons.hourglass_empty,
                                ),
                              ),
                            ],
                          ),
                          if (data.newlyLiveCodes.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFE6F7EE),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFF81C7A5)),
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.campaign, color: Color(0xFF1B8A5A)),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      'New data arrived for ${data.newlyLiveCodes.join(", ")} in the latest check!',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF125A3B),
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 14),
                          TextField(
                            controller: _searchController,
                            onChanged: (value) => setState(() => _searchQuery = value),
                            decoration: InputDecoration(
                              hintText: 'Search state or code (e.g. Gujarat, S06)...',
                              prefixIcon: const Icon(Icons.search),
                              suffixIcon: _searchQuery.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear),
                                      onPressed: () {
                                        _searchController.clear();
                                        setState(() => _searchQuery = '');
                                      },
                                    )
                                  : null,
                              filled: true,
                              fillColor: Colors.white,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 0,
                                horizontal: 16,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide(color: Colors.grey.shade300),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide(color: Colors.grey.shade300),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            children: [
                              ChoiceChip(
                                label: Text('All (${data.totalStates})'),
                                selected: _filter == _StateFilter.all,
                                onSelected: (_) => setState(() => _filter = _StateFilter.all),
                              ),
                              ChoiceChip(
                                label: Text('Live (${data.dataHasComeCount})'),
                                selected: _filter == _StateFilter.live,
                                onSelected: (_) => setState(() => _filter = _StateFilter.live),
                              ),
                              ChoiceChip(
                                label: Text('Pending (${data.dataHasNotComeCount})'),
                                selected: _filter == _StateFilter.pending,
                                onSelected: (_) =>
                                    setState(() => _filter = _StateFilter.pending),
                              ),
                              if (data.newlyLiveCodes.isNotEmpty)
                                ChoiceChip(
                                  label: Text('New (${data.newlyLiveCodes.length})'),
                                  selected: _filter == _StateFilter.newlyLive,
                                  onSelected: (_) =>
                                      setState(() => _filter = _StateFilter.newlyLive),
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          if (filtered.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 32),
                              child: Center(
                                child: Text(
                                  'No matching states found.',
                                  style: TextStyle(color: Colors.grey.shade600),
                                ),
                              ),
                            )
                          else
                            ...filtered.map(
                              (state) => _StateCard(
                                state: state,
                                isNew: data.newlyLiveCodes.contains(state.stateCode),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
          // Keep a 1x1 non-interactive WebView mounted only during an active live check
          // so JS/fetch timers are never throttled by Android.
          if (_checkingLive && _liveChecker != null)
            Positioned(
              right: 0,
              bottom: 0,
              width: 1,
              height: 1,
              child: IgnorePointer(
                child: Opacity(
                  opacity: 0.01,
                  child: WebViewWidget(controller: _liveChecker!.controller),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SourceBanner extends StatelessWidget {
  final bool isCloud;
  final bool isLiveDeviceCheck;
  final String year;
  final String checkedLabel;
  final bool alertsActive;

  const _SourceBanner({
    required this.isCloud,
    required this.isLiveDeviceCheck,
    required this.year,
    required this.checkedLabel,
    required this.alertsActive,
  });

  @override
  Widget build(BuildContext context) {
    final bool isLive = isCloud || isLiveDeviceCheck;
    final bg = isLive ? const Color(0xFFE8F5E9) : const Color(0xFFFFF8E1);
    final fg = isLive ? const Color(0xFF1B5E20) : const Color(0xFF8A5300);
    final border = isLive ? const Color(0xFFA5D6A7) : const Color(0xFFFFE082);

    final title = isLiveDeviceCheck
        ? 'LIVE PHONE CHECK • Year $year${alertsActive ? " • Alerts ON" : ""}'
        : (isCloud
            ? 'LIVE CLOUD SYNC • Year $year${alertsActive ? " • Alerts ON" : ""}'
            : 'LOCAL SNAPSHOT • Year $year (tap refresh to check live)');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(
            isLiveDeviceCheck
                ? Icons.travel_explore
                : (isCloud ? Icons.cloud_done : Icons.cloud_off),
            size: 20,
            color: fg,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 12,
                    color: fg,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Last checked: $checkedLabel',
                  style: TextStyle(fontSize: 11.5, color: fg.withValues(alpha: 0.85)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  final String label;
  final String value;
  final Color color;
  final IconData icon;

  const _SummaryCard({
    required this.label,
    required this.value,
    required this.color,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              color: Colors.grey.shade700,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _StateCard extends StatelessWidget {
  final StateStatus state;
  final bool isNew;

  const _StateCard({
    required this.state,
    required this.isNew,
  });

  @override
  Widget build(BuildContext context) {
    final badgeBg = state.isLive ? const Color(0xFFE6F7EE) : const Color(0xFFFFF3E0);
    final badgeFg = state.isLive ? const Color(0xFF1B8A5A) : const Color(0xFFC26A00);

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isNew ? const Color(0xFF1B8A5A) : Colors.grey.shade200,
          width: isNew ? 1.5 : 1,
        ),
      ),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
        leading: CircleAvatar(
          radius: 19,
          backgroundColor: badgeBg,
          child: Text(
            state.stateCode,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w800,
              color: badgeFg,
            ),
          ),
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                state.stateName,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14.5),
              ),
            ),
            if (isNew)
              Container(
                margin: const EdgeInsets.only(left: 6),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFF1B8A5A),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'NEW',
                  style: TextStyle(
                    fontSize: 9.5,
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      state.isLive ? 'DATA HAS COME' : 'NOT COME YET',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: badgeFg,
                      ),
                    ),
                  ),
                  if (state.isLive) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        '${state.districtCount} dist • ${state.acCount} ACs',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
                      ),
                    ),
                  ],
                ],
              ),
              if (state.isLive && state.languages.isNotEmpty) ...[
                const SizedBox(height: 5),
                Row(
                  children: [
                    const Icon(Icons.translate, size: 12.5, color: Color(0xFF1A237E)),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        state.languages,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF1A237E),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        children: [
          const Divider(height: 12),
          _DetailRow(label: 'State Code', value: state.stateCode),
          _DetailRow(label: 'Year Of Revision', value: state.year),
          _DetailRow(
            label: 'Dropdown Columns',
            value: '${state.totalSelects} total (${state.extraSelectCount} added)',
          ),
          if (state.languages.isNotEmpty)
            _DetailRow(label: 'Languages', value: state.languages),
          if (state.rollTypes.isNotEmpty)
            _DetailRow(label: 'Roll Type', value: state.rollTypes),
          if (state.extraColumns.isNotEmpty)
            _DetailRow(label: 'Extra Columns', value: state.extraColumns),
          if (state.isLive) ...[
            _DetailRow(label: 'Districts', value: state.districtCount.toString()),
            _DetailRow(label: 'Assembly Constituencies', value: state.acCount.toString()),
          ],
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  final String label;
  final String value;

  const _DetailRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 145,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}
