class StateStatus {
  final int index;
  final String stateCode;
  final String stateName;
  final String year;
  final int totalSelects;
  final int extraSelectCount;
  final String extraColumns;
  final String rollTypes;
  final String languages;
  final int districtCount;
  final int acCount;
  final int? apiStatus;
  final String status;
  final String error;

  const StateStatus({
    required this.index,
    required this.stateCode,
    required this.stateName,
    required this.year,
    required this.totalSelects,
    required this.extraSelectCount,
    required this.extraColumns,
    required this.rollTypes,
    this.languages = '',
    required this.districtCount,
    required this.acCount,
    required this.apiStatus,
    required this.status,
    required this.error,
  });

  bool get isLive => status == 'DATA HAS COME';

  Map<String, dynamic> toJson() => {
        'index': index,
        'state_code': stateCode,
        'state_name': stateName,
        'year': year,
        'total_selects': totalSelects,
        'extra_select_count': extraSelectCount,
        'extra_columns': extraColumns,
        'roll_types': rollTypes,
        'languages': languages,
        'district_count': districtCount,
        'ac_count': acCount,
        'api_status': apiStatus,
        'status': status,
        'error': error,
      };

  factory StateStatus.fromJson(Map<String, dynamic> json) {
    return StateStatus(
      index: (json['index'] as num?)?.toInt() ?? 0,
      stateCode: (json['state_code'] ?? '').toString(),
      stateName: (json['state_name'] ?? '').toString(),
      year: (json['year'] ?? '').toString(),
      totalSelects: (json['total_selects'] as num?)?.toInt() ?? 0,
      extraSelectCount: (json['extra_select_count'] as num?)?.toInt() ?? 0,
      extraColumns: (json['extra_columns'] ?? '').toString(),
      rollTypes: (json['roll_types'] ?? '').toString(),
      languages: (json['languages'] ?? '').toString(),
      districtCount: (json['district_count'] as num?)?.toInt() ?? 0,
      acCount: (json['ac_count'] as num?)?.toInt() ?? 0,
      apiStatus: (json['api_status'] as num?)?.toInt(),
      status: (json['status'] ?? 'DATA HAS NOT COME').toString(),
      error: (json['error'] ?? '').toString(),
    );
  }
}

class MonitorSnapshot {
  final String checkedAt;
  final String url;
  final String year;
  final int totalStates;
  final int dataHasComeCount;
  final int dataHasNotComeCount;
  final List<String> newlyLiveCodes;
  final List<StateStatus> results;
  final bool isFromCloud;
  final bool isFromLiveDeviceCheck;

  const MonitorSnapshot({
    required this.checkedAt,
    required this.url,
    required this.year,
    required this.totalStates,
    required this.dataHasComeCount,
    required this.dataHasNotComeCount,
    required this.newlyLiveCodes,
    required this.results,
    required this.isFromCloud,
    this.isFromLiveDeviceCheck = false,
  });

  DateTime? get checkedAtDateTime => DateTime.tryParse(checkedAt)?.toLocal();

  Map<String, dynamic> toJson() => {
        'checked_at': checkedAt,
        'url': url,
        'year': year,
        'total_states': totalStates,
        'data_has_come_count': dataHasComeCount,
        'data_has_not_come_count': dataHasNotComeCount,
        'newly_live_codes': newlyLiveCodes,
        'results': results.map((r) => r.toJson()).toList(),
      };

  factory MonitorSnapshot.fromJson(
    Map<String, dynamic> json, {
    required bool isFromCloud,
    bool isFromLiveDeviceCheck = false,
  }) {
    final rawResults = (json['results'] as List<dynamic>? ?? [])
        .whereType<Map<String, dynamic>>()
        .map(StateStatus.fromJson)
        .toList();

    rawResults.sort((a, b) => a.stateName.compareTo(b.stateName));

    final rawNewCodes = (json['newly_live_codes'] as List<dynamic>? ?? [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();

    return MonitorSnapshot(
      checkedAt: (json['checked_at'] ?? '').toString(),
      url: (json['url'] ?? 'https://voters.eci.gov.in/download-eroll').toString(),
      year: (json['year'] ?? '2027').toString(),
      totalStates: (json['total_states'] as num?)?.toInt() ?? rawResults.length,
      dataHasComeCount: (json['data_has_come_count'] as num?)?.toInt() ??
          rawResults.where((r) => r.isLive).length,
      dataHasNotComeCount: (json['data_has_not_come_count'] as num?)?.toInt() ??
          rawResults.where((r) => !r.isLive).length,
      newlyLiveCodes: rawNewCodes,
      results: rawResults,
      isFromCloud: isFromCloud,
      isFromLiveDeviceCheck: isFromLiveDeviceCheck,
    );
  }
}

class MonitorEvent {
  final String timestamp;
  final String title;
  final String body;
  final String year;
  final String source;

  const MonitorEvent({
    required this.timestamp,
    required this.title,
    required this.body,
    required this.year,
    this.source = 'cloud',
  });

  DateTime? get dateTime => DateTime.tryParse(timestamp)?.toLocal();

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp,
        'title': title,
        'body': body,
        'year': year,
        'source': source,
      };

  factory MonitorEvent.fromJson(Map<String, dynamic> json) {
    return MonitorEvent(
      timestamp: (json['timestamp'] ?? '').toString(),
      title: (json['title'] ?? 'Roll Update').toString(),
      body: (json['body'] ?? '').toString(),
      year: (json['year'] ?? '').toString(),
      source: (json['source'] ?? 'cloud').toString(),
    );
  }
}
