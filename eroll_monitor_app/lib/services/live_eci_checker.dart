import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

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
/// https://voters.eci.gov.in/download-eroll using an embedded WebView.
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
  bool _retriedErollLoad = false;
  bool _disposed = false;
  Timer? _timeoutTimer;
  String _lastGatewayError = '';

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
            final url = err.url ?? '';
            if (url.contains('gateway-voters.eci.gov.in') ||
                url.contains('get-publish-eroll-type')) {
              _lastGatewayError = '${err.description} (code ${err.errorCode})';
            }
            if (_running && err.isForMainFrame == true) {
              _fail('Could not load ECI portal: ${err.description}');
            }
          },
        ),
      );

    // Enable third-party cookies on Android WebView so voters.eci.gov.in can call
    // cross-origin gateway-voters.eci.gov.in (which sets Access-Control-Allow-Credentials: true).
    final platformController = controller.platform;
    if (platformController is AndroidWebViewController) {
      final cookieManager = WebViewCookieManager().platform;
      if (cookieManager is AndroidWebViewCookieManager) {
        cookieManager.setAcceptThirdPartyCookies(platformController, true);
      }
    }
  }

  bool get isRunning => _running;

  void start() {
    if (_running || _disposed) return;
    _running = true;
    _stageHomeDone = false;
    _stageErollStarted = false;
    _retriedErollLoad = false;
    _lastGatewayError = '';

    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(const Duration(seconds: 210), () {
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
    final extra = _lastGatewayError.isNotEmpty ? ' [$_lastGatewayError]' : '';
    onError('$message$extra');
  }

  Future<void> _handlePageFinished(String url) async {
    if (!_running || _disposed) return;

    if (!_stageHomeDone && url.startsWith(_homeUrl) && !url.contains('download-eroll')) {
      _stageHomeDone = true;
      onProgress(const LiveCheckProgress(message: 'Loading Electoral Roll page...'));
      await Future<void>.delayed(const Duration(milliseconds: 1600));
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

  Future<void> _handleJsMessage(JavaScriptMessage msg) async {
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
      } else if (type == 'retry_load' && !_retriedErollLoad) {
        _retriedErollLoad = true;
        _stageErollStarted = false;
        onProgress(const LiveCheckProgress(message: 'Retrying ECI page load...'));
        await controller.loadRequest(Uri.parse(_homeUrl));
        _stageHomeDone = false;
      } else if (type == 'done') {
        _running = false;
        _timeoutTimer?.cancel();

        final rawResults = (data['results'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();
        final year = (data['year'] ?? '2027').toString();

        final errorCount =
            rawResults.where((r) => (r['error'] ?? '').toString().isNotEmpty).length;
        final liveCount =
            rawResults.where((r) => r['status'] == 'DATA HAS COME').length;

        if (rawResults.isEmpty) {
          _fail('No state options were found on ECI portal.');
          return;
        }
        if (errorCount > (rawResults.length * 0.25)) {
          final sampleErr = rawResults
              .map((r) => (r['error'] ?? '').toString())
              .firstWhere((e) => e.isNotEmpty, orElse: () => 'API error');
          final gw = _lastGatewayError.isNotEmpty ? ' | $_lastGatewayError' : '';
          onError(
            'Live check aborted ($errorCount/${rawResults.length} failed: $sampleErr$gw). '
            'Keeping previous valid data.',
          );
          return;
        }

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
    let stateSel = null;
    for (let i = 0; i < 45; i++) {
      stateSel = document.getElementById('stateCode');
      if (stateSel && stateSel.options && stateSel.options.length > 10) break;
      await sleep(500);
    }
    if (!stateSel || stateSel.options.length <= 10) {
      send({ type: 'retry_load', message: 'State dropdown did not load yet.' });
      return;
    }

    await sleep(1800);

    if (!window.__eciHooked) {
      window.__eciHooked = true;
      window.__eciSeq = 0;
      window.__eciLastStatus = null;
      window.__eciLastBody = '';

      const origFetch = window.fetch;
      if (origFetch) {
        window.fetch = async function (...args) {
          const url = typeof args[0] === 'string' ? args[0] : (args[0]?.url || '');
          const isTarget = url.includes('get-publish-eroll-type');
          try {
            const resp = await origFetch.apply(this, args);
            if (isTarget) {
              window.__eciLastStatus = resp.status;
              try {
                const txt = await resp.clone().text();
                window.__eciLastBody = txt.slice(0, 1200);
              } catch (_) {
                window.__eciLastBody = '';
              }
              window.__eciSeq = (window.__eciSeq || 0) + 1;
            }
            return resp;
          } catch (err) {
            if (isTarget) {
              window.__eciLastStatus = 0;
              window.__eciLastBody = String(err).slice(0, 300);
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
          this.addEventListener('error', () => {
            this.__eciXhrErr = 'XHR network/CORS/TLS error';
          });
          this.addEventListener('loadend', () => {
            window.__eciLastStatus = this.status || 0;
            try {
              const txt = (this.responseText || '').slice(0, 1200);
              window.__eciLastBody = txt || this.__eciXhrErr || '';
            } catch (_) {
              window.__eciLastBody = this.__eciXhrErr || '';
            }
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

    const triggerSelect = (code) => {
      const sel = document.getElementById('stateCode');
      const prevVal = sel.value;
      valueSetter.call(sel, code);
      if (sel._valueTracker) sel._valueTracker.setValue(prevVal);
      sel.dispatchEvent(new Event('input', { bubbles: true }));
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    };

    const results = [];
    let consecutiveZero = 0;

    for (let i = 0; i < stateOptions.length; i++) {
      const opt = stateOptions[i];
      send({
        type: 'progress',
        current: i + 1,
        total: stateOptions.length,
        message: `Checking ${i + 1}/${stateOptions.length}: ${opt.text}`
      });

      let prevSeq = window.__eciSeq || 0;
      triggerSelect(opt.value);

      let waited = 0;
      while ((window.__eciSeq || 0) === prevSeq && waited < 10000) {
        await sleep(120);
        waited += 120;
      }

      if ((window.__eciSeq || 0) === prevSeq) {
        triggerSelect('');
        await sleep(250);
        prevSeq = window.__eciSeq || 0;
        triggerSelect(opt.value);
        waited = 0;
        while ((window.__eciSeq || 0) === prevSeq && waited < 10000) {
          await sleep(120);
          waited += 120;
        }
      }

      const seqOk = (window.__eciSeq || 0) > prevSeq;
      const apiStatus = window.__eciLastStatus;
      const rawBody = window.__eciLastBody || '';

      let errMsg = '';
      let apiSaysLive = null;
      let apiRollTypes = [];

      if (!seqOk) {
        errMsg = 'Timed out waiting for roll-type API';
      } else if (apiStatus !== 200) {
        const detail = rawBody ? ` (${rawBody.slice(0, 120)})` : '';
        errMsg = `ECI API returned HTTP ${apiStatus}${detail}`;
      } else {
        try {
          const parsed = JSON.parse(rawBody);
          const sc = parsed.statusCode;
          const st = String(parsed.status || '').toLowerCase();
          const payload = Array.isArray(parsed.payload) ? parsed.payload : [];
          if (st === 'success' && sc === 200 && payload.length > 0) {
            apiSaysLive = true;
            apiRollTypes = payload
              .map((p) => (p.description || p.label || p.rollType || p.id || '').toString().trim())
              .filter(Boolean);
          } else if (sc === 417 || String(parsed.message || '').toLowerCase().includes('not available')) {
            apiSaysLive = false;
          } else {
            errMsg = `Unexpected API response: ${String(parsed.message || sc || 'unknown').slice(0, 80)}`;
          }
        } catch (_) {
          errMsg = 'Could not parse ECI API JSON response';
        }
      }

      if (seqOk && apiStatus === 0) {
        consecutiveZero++;
        if (consecutiveZero >= 3) {
          const detail = rawBody ? ` (${rawBody.slice(0, 120)})` : '';
          send({
            type: 'error',
            message: `ECI API blocked/unreachable on phone WebView: HTTP 0${detail}. Use Sync from Cloud instead.`
          });
          return;
        }
      } else {
        consecutiveZero = 0;
      }

      await sleep(apiSaysLive ? 600 : 250);

      const selects = Array.from(document.querySelectorAll('select'));
      const extraSelects = selects.filter((s) => !baseIds.has(s.id));
      const extraCols = extraSelects.map((s) => {
        const lbl = s.id ? document.querySelector(`label[for="${s.id}"]`) : null;
        return lbl ? lbl.innerText.replace('*', '').trim() : (s.name || s.id || 'unknown');
      });

      const rollSel = document.getElementById('roleType');
      const distSel = document.getElementById('district');
      const acSel = document.getElementById('constituency');

      const domRollTypes = rollSel
        ? Array.from(rollSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select'))
            .map((o) => o.text.trim())
        : [];
      const distCount = distSel
        ? Array.from(distSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select')).length
        : 0;
      const acOptions = acSel
        ? Array.from(acSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select'))
        : [];
      const acCount = acOptions.length;

      let langList = [];
      const langSel = document.getElementById('langCd');
      if (langSel) {
        langList = Array.from(langSel.options)
          .filter((o) => o.value && !o.text.toLowerCase().includes('select'))
          .map((o) => o.text.trim());
      }
      if (langList.length === 0 && langSel && acSel && acOptions.length > 0) {
        const prevVal = acSel.value;
        valueSetter.call(acSel, acOptions[0].value);
        if (acSel._valueTracker) acSel._valueTracker.setValue(prevVal);
        acSel.dispatchEvent(new Event('input', { bubbles: true }));
        acSel.dispatchEvent(new Event('change', { bubbles: true }));
        for (let lw = 0; lw < 15; lw++) {
          await sleep(150);
          const curLangSel = document.getElementById('langCd');
          if (!curLangSel) break;
          const opts = Array.from(curLangSel.options)
            .filter((o) => o.value && !o.text.toLowerCase().includes('select'))
            .map((o) => o.text.trim());
          if (opts.length > 0) {
            langList = opts;
            break;
          }
        }
      }

      const hasData = apiSaysLive === true || extraSelects.length > 0;
      const rollTypes = domRollTypes.length > 0 ? domRollTypes : apiRollTypes;

      results.push({
        index: i + 1,
        state_code: opt.value,
        state_name: opt.text,
        year,
        total_selects: hasData ? Math.max(selects.length, 6) : selects.length,
        extra_select_count: hasData ? Math.max(extraSelects.length, 4) : 0,
        extra_columns: extraCols.length > 0
          ? extraCols.join(', ')
          : (hasData ? 'Roll Type, District, Assembly Constituency, Select Language' : ''),
        roll_types: rollTypes.join('; '),
        languages: langList.join(', '),
        district_count: distCount,
        ac_count: acCount,
        api_status: apiStatus,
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
