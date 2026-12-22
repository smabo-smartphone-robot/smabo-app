/// What the tools may do, whoever calls them: the LLM (agent.dart) and the apps
/// that use the MCP server (mcp.dart), which works while the LLM is off. Not one
/// of the LLM's settings, only kept in the same place.
///
///   GET  /tools/config   {"allow_motion", "allow_camera", "allow_location"}
///   POST /tools/config   change some of them → the settings
library;

import 'dart:io';

import 'http_json.dart';

class ToolPermissions {
  ToolPermissions({this.allowMotion = false, this.allowCamera = false, this.allowLocation = false});

  /// Moving tools, extensions' too.
  bool allowMotion;

  /// The photo (`look`) and what the image processing finds: they go to whoever
  /// calls (the LLM's server).
  bool allowCamera;

  /// Where the phone is (`get_location`).
  bool allowLocation;

  Map<String, dynamic> toJson() =>
      {'allow_motion': allowMotion, 'allow_camera': allowCamera, 'allow_location': allowLocation};

  /// Read saved settings (fields that are missing or wrong keep their values).
  void applySaved(Map<String, dynamic> j) {
    bool pick(String k, bool fallback) => j[k] is bool ? j[k] as bool : fallback;
    allowMotion = pick('allow_motion', allowMotion);
    allowCamera = pick('allow_camera', allowCamera);
    allowLocation = pick('allow_location', allowLocation);
  }

  /// Apply the fields in [j]; an error message and no change when one is wrong.
  String? patch(Map<String, dynamic> j) {
    final known = toJson();
    for (final MapEntry(key: k, value: v) in j.entries) {
      if (!known.containsKey(k)) return 'unknown field $k';
      if (v is! bool) return '$k must be a boolean';
    }
    applySaved(j);
    return null;
  }

  /// Handle [req] when it is for `/tools/config`; false otherwise. [change]
  /// applies a patch and saves it.
  Future<bool> handle(HttpRequest req, Future<String?> Function(Map<String, dynamic>) change) =>
      settingsApi(req, '/tools/config', toJson, change);
}
