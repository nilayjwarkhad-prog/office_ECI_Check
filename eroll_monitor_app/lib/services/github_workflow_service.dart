import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class CloudRunProgress {
  final String message;
  final String status; // dispatching, queued, in_progress, completed
  final String? conclusion; // success, failure, cancelled

  const CloudRunProgress({
    required this.message,
    required this.status,
    this.conclusion,
  });

  bool get isDone => status == 'completed';
  bool get isSuccess => isDone && conclusion == 'success';
}

/// Triggers the GitHub Actions workflow (`check_and_notify.yml`) directly from the
/// mobile app and watches its status until completion.
///
/// The fine-grained GitHub token (scoped ONLY to `office_ECI_Check` with
/// `Actions: Read and write` permission) is stored locally on the user's phone
/// and is never hardcoded in source code or committed to the repository.
class GitHubWorkflowService {
  static const String owner = 'nilayjwarkhad-prog';
  static const String repo = 'office_ECI_Check';
  static const String workflowFile = 'check_and_notify.yml';
  static const String branch = 'main';
  static const String _tokenPrefKey = 'github_actions_pat';

  static Uri get _dispatchUri => Uri.parse(
        'https://api.github.com/repos/$owner/$repo/actions/workflows/$workflowFile/dispatches',
      );

  static Uri get _runsUri => Uri.parse(
        'https://api.github.com/repos/$owner/$repo/actions/workflows/$workflowFile/runs?event=workflow_dispatch&per_page=5',
      );

  Future<String?> getToken() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_tokenPrefKey)?.trim();
    return (token != null && token.isNotEmpty) ? token : null;
  }

  Future<bool> hasToken() async => (await getToken()) != null;

  Future<void> saveToken(String token) async {
    final prefs = await SharedPreferences.getInstance();
    final cleaned = token.trim();
    if (cleaned.isEmpty) {
      await prefs.remove(_tokenPrefKey);
    } else {
      await prefs.setString(_tokenPrefKey, cleaned);
    }
  }

  Future<void> clearToken() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenPrefKey);
  }

  Map<String, String> _headers(String? token) {
    final h = <String, String>{
      'Accept': 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
    };
    if (token != null && token.isNotEmpty) {
      h['Authorization'] = 'Bearer $token';
    }
    return h;
  }

  /// Dispatches the workflow and returns the UTC timestamp just before dispatching.
  Future<DateTime> triggerWorkflow() async {
    final token = await getToken();
    if (token == null) {
      throw StateError('GitHub token is not configured yet.');
    }

    // Small backward buffer accounts for minor clock skew between phone and GitHub.
    final dispatchedAt = DateTime.now().toUtc().subtract(const Duration(seconds: 5));

    final resp = await http
        .post(
          _dispatchUri,
          headers: {
            ..._headers(token),
            'Content-Type': 'application/json',
          },
          body: jsonEncode({'ref': branch}),
        )
        .timeout(const Duration(seconds: 20));

    if (resp.statusCode == 204) {
      return dispatchedAt;
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw StateError(
        'GitHub token rejected (HTTP ${resp.statusCode}). '
        'Make sure it has "Actions: Read and write" access on $owner/$repo.',
      );
    }
    throw StateError('Could not start cloud workflow (HTTP ${resp.statusCode}).');
  }

  /// Polls the triggered workflow run until it completes or times out.
  Stream<CloudRunProgress> watchTriggeredRun(DateTime dispatchedAt) async* {
    final token = await getToken();
    int? trackedRunId;
    final deadline = DateTime.now().add(const Duration(minutes: 6));

    yield const CloudRunProgress(
      status: 'queued',
      message: 'Cloud workflow started! Waiting for GitHub runner...',
    );

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(seconds: 5));

      try {
        final resp = await http
            .get(_runsUri, headers: _headers(token))
            .timeout(const Duration(seconds: 15));

        if (resp.statusCode != 200) {
          continue;
        }

        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final runs = (data['workflow_runs'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();

        Map<String, dynamic>? match;
        if (trackedRunId != null) {
          for (final r in runs) {
            if ((r['id'] as num?)?.toInt() == trackedRunId) {
              match = r;
              break;
            }
          }
        } else {
          for (final r in runs) {
            final createdRaw = (r['created_at'] ?? '').toString();
            final createdDt = DateTime.tryParse(createdRaw)?.toUtc();
            if (createdDt != null && !createdDt.isBefore(dispatchedAt)) {
              match = r;
              trackedRunId = (r['id'] as num?)?.toInt();
              break;
            }
          }
        }

        if (match == null) {
          yield const CloudRunProgress(
            status: 'queued',
            message: 'Waiting for cloud run to register...',
          );
          continue;
        }

        final status = (match['status'] ?? '').toString();
        final conclusion = match['conclusion']?.toString();
        final runNum = (match['run_number'] as num?)?.toInt();
        final label = runNum != null ? 'Run #$runNum' : 'Cloud run';

        if (status == 'completed') {
          yield CloudRunProgress(
            status: 'completed',
            conclusion: conclusion ?? 'unknown',
            message: conclusion == 'success'
                ? '$label finished! Syncing fresh data...'
                : '$label ended with status: ${conclusion ?? "unknown"}',
          );
          return;
        } else if (status == 'in_progress') {
          yield CloudRunProgress(
            status: 'in_progress',
            message: '$label running in cloud (checking all 36 states)...',
          );
        } else {
          yield CloudRunProgress(
            status: 'queued',
            message: '$label queued on GitHub Cloud...',
          );
        }
      } catch (_) {
        // Keep polling through brief mobile network hiccups.
      }
    }

    yield const CloudRunProgress(
      status: 'completed',
      conclusion: 'timeout',
      message: 'Cloud run is taking longer than expected. Tap Sync from Cloud shortly.',
    );
  }
}
