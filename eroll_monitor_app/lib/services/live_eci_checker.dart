import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/state_status.dart';

class LiveCheckProgress {
  final String message;
  final int current;
  final int total;

  const LiveCheckProgress({
    required this.message,
    this.current = 0,
    this.total = 0,
  });

  double? get fraction => total > 0 ? (current / total).clamp(0.0, 1.0) : null;
}

/// Runs a live 36-state check directly on the phone against
/// https://voters.eci.gov.in/download-eroll using a tiny embedded WebView.
///
/// The WebView visits the homepage first (so the SPA JS bundle loads cleanly),
/// then navigates to /download-eroll, hooks fetch/XHR to detect each
/// `get-publish-eroll-type` response, and selects each state in `#stateCode`.
class LiveEciWebChecker {
  static const String _homeUrl = 'https://voters.eci.gov.in/';
  static const String _erollUrl = 'https://voters.eci.gov.in/download-eroll';

  final void Function(LiveCheckProgress progress) onProgress;
  final void Function(MonitorSnapshot snapshot) onComplete;
  final void Function(String error) onError;

  late final WebViewController controller;
  bool _running = false;
  bool _stageHomeDone = false;
  bool _stageErollStarted = false;
  bool _disposed = false;
  Timer? _timeoutTimer;

  LiveEciWebChecker({
    required this.onProgress,
    required this.onComplete,
    required this.onError,
  }) {
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.transparent)
      ..addJavaScriptChannel(
        'EciChannel',
        onMessageReceived: _handleJsMessage,
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: _handlePageFinished,
          onWebResourceError: (err) {
            if (_running && err.isForMainFrame == true) {
              _fail('Could not load ECI portal: ${err.description}');
            }
          },
        ),
      );
  }

  bool get isRunning => _running;

  void start() {
    if (_running || _disposed) return;
    _running = true;
    _stageHomeDone = false;
    _stageErollStarted = false;

    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(const Duration(seconds: 180), () {
      if (_running) {
        _fail('Live check timed out. Please check internet connection and retry.');
      }
    });

    onProgress(const LiveCheckProgress(message: 'Opening voters.eci.gov.in...'));
    controller.loadRequest(Uri.parse(_homeUrl));
  }

  void dispose() {
    _disposed = true;
    _running = false;
    _timeoutTimer?.cancel();
  }

  void _fail(String message) {
    if (!_running || _disposed) return;
    _running = false;
    _timeoutTimer?.cancel();
    onError(message);
  }

  Future<void> _handlePageFinished(String url) async {
    if (!_running || _disposed) return;

    if (!_stageHomeDone && url.startsWith(_homeUrl) && !url.contains('download-eroll')) {
      _stageHomeDone = true;
      onProgress(const LiveCheckProgress(message: 'Loading Electoral Roll page...'));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (!_running || _disposed) return;
      await controller.loadRequest(Uri.parse(_erollUrl));
      return;
    }

    if (url.contains('download-eroll') && !_stageErollStarted) {
      _stageErollStarted = true;
      onProgress(const LiveCheckProgress(message: 'Waiting for State dropdown...'));
      await controller.runJavaScript(_scanScript);
    }
  }

  void _handleJsMessage(JavaScriptMessage msg) {
    if (!_running || _disposed) return;
    try {
      final data = jsonDecode(msg.message) as Map<String, dynamic>;
      final type = (data['type'] ?? '').toString();

      if (type == 'progress') {
        onProgress(
          LiveCheckProgress(
            message: (data['message'] ?? 'Checking...').toString(),
            current: (data['current'] as num?)?.toInt() ?? 0,
            total: (data['total'] as num?)?.toInt() ?? 0,
          ),
        );
      } else if (type == 'done') {
        _running = false;
        _timeoutTimer?.cancel();

        final rawResults = (data['results'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();
        final year = (data['year'] ?? '2027').toString();
        final liveCount =
            rawResults.where((r) => r['status'] == 'DATA HAS COME').length;

        final snapshot = MonitorSnapshot.fromJson(
          {
            'checked_at': DateTime.now().toUtc().toIso8601String(),
            'url': _erollUrl,
            'year': year,
            'total_states': rawResults.length,
            'data_has_come_count': liveCount,
            'data_has_not_come_count': rawResults.length - liveCount,
            'newly_live_codes': <String>[],
            'results': rawResults,
          },
          isFromCloud: false,
          isFromLiveDeviceCheck: true,
        );
        onComplete(snapshot);
      } else if (type == 'error') {
        _fail((data['message'] ?? 'Live check failed').toString());
      }
    } catch (e) {
      _fail('Unexpected response during live check: $e');
    }
  }

  static const String _scanScript = r'''
(async () => {
  const send = (obj) => {
    try { EciChannel.postMessage(JSON.stringify(obj)); } catch (_) {}
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  try {
    // 1. Wait for #stateCode dropdown to render
    let stateSel = null;
    for (let i = 0; i < 60; i++) {
      stateSel = document.getElementById('stateCode');
      if (stateSel && stateSel.options && stateSel.options.length > 5) break;
      await sleep(500);
    }
    if (!stateSel || stateSel.options.length <= 5) {
      send({ type: 'error', message: 'State dropdown did not load on ECI portal.' });
      return;
    }

    // 2. Patch fetch & XMLHttpRequest once to track get-publish-eroll-type completion
    if (!window.__eciHooked) {
      window.__eciHooked = true;
      window.__eciSeq = 0;
      window.__eciLastStatus = null;

      const origFetch = window.fetch;
      if (origFetch) {
        window.fetch = async function (...args) {
          const url = typeof args[0] === 'string' ? args[0] : (args[0]?.url || '');
          try {
            const resp = await origFetch.apply(this, args);
            if (url.includes('get-publish-eroll-type')) {
              window.__eciLastStatus = resp.status;
              window.__eciSeq = (window.__eciSeq || 0) + 1;
            }
            return resp;
          } catch (err) {
            if (url.includes('get-publish-eroll-type')) {
              window.__eciLastStatus = 0;
              window.__eciSeq = (window.__eciSeq || 0) + 1;
            }
            throw err;
          }
        };
      }

      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__eciUrl = typeof url === 'string' ? url : '';
        return origOpen.apply(this, arguments);
      };
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function () {
        if (this.__eciUrl && this.__eciUrl.includes('get-publish-eroll-type')) {
          this.addEventListener('loadend', () => {
            window.__eciLastStatus = this.status || 0;
            window.__eciSeq = (window.__eciSeq || 0) + 1;
          });
        }
        return origSend.apply(this, arguments);
      };
    }

    const revSel = document.getElementById('revyear');
    const year = revSel ? (revSel.value || '2027') : '2027';

    const stateOptions = Array.from(stateSel.options)
      .map((o) => ({ value: o.value, text: o.text.trim() }))
      .filter((o) => o.value && o.text.toLowerCase() !== 'select state');

    const baseIds = new Set(['stateCode', 'revyear']);
    const valueSetter = Object.getOwnPropertyDescriptor(
      window.HTMLSelectElement.prototype,
      'value'
    ).set;

    const results = [];
    for (let i = 0; i < stateOptions.length; i++) {
      const opt = stateOptions[i];
      send({
        type: 'progress',
        current: i + 1,
        total: stateOptions.length,
        message: `Checking ${i + 1}/${stateOptions.length}: ${opt.text}`
      });

      const prevSeq = window.__eciSeq || 0;
      const sel = document.getElementById('stateCode');
      valueSetter.call(sel, opt.value);
      sel.dispatchEvent(new Event('change', { bubbles: true }));

      // Wait for roll-type API response
      let errMsg = '';
      let waited = 0;
      while ((window.__eciSeq || 0) === prevSeq && waited < 12000) {
        await sleep(120);
        waited += 120;
      }
      if ((window.__eciSeq || 0) === prevSeq) {
        errMsg = 'Timed out waiting for roll-type API';
      }
      await sleep(380);

      const selects = Array.from(document.querySelectorAll('select'));
      const extraSelects = selects.filter((s) => !baseIds.has(s.id));
      const extraCols = extraSelects.map((s) => {
        const lbl = s.id ? document.querySelector(`label[for="${s.id}"]`) : null;
        return lbl ? lbl.innerText.replace('*', '').trim() : (s.name || s.id || 'unknown');
      });

      const rollSel = document.getElementById('roleType');
      const distSel = document.getElementById('district');
      const acSel = document.getElementById('constituency');

      const rollTypes = rollSel
        ? Array.from(rollSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select'))
            .map((o) => o.text.trim())
        : [];
      const distCount = distSel
        ? Array.from(distSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select')).length
        : 0;
      const acCount = acSel
        ? Array.from(acSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select')).length
        : 0;

      const hasData = extraSelects.length > 0;
      results.push({
        index: i + 1,
        state_code: opt.value,
        state_name: opt.text,
        year,
        total_selects: selects.length,
        extra_select_count: extraSelects.length,
        extra_columns: extraCols.join(', '),
        roll_types: rollTypes.join('; '),
        district_count: distCount,
        ac_count: acCount,
        api_status: window.__eciLastStatus,
        status: hasData ? 'DATA HAS COME' : 'DATA HAS NOT COME',
        error: errMsg
      });
    }

    send({ type: 'done', year, results });
  } catch (e) {
    send({ type: 'error', message: String(e) });
  }
})();
''';
}
