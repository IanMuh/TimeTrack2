import 'dart:convert';

import 'sync_bundle.dart';

/// SyncBundle 编解码（LAN / 文件互通共用）。
///
/// - encode：2 空格缩进 pretty JSON（明文，含备注/时间戳/设备信息——文档化）
/// - decode：顶层必须对象；`schema_version` 必须在 1..2 否则拒绝（不做迁移）；
///   必填字段校验先于任何写库（解析失败不落库）
class SyncBundleCodec {
  const SyncBundleCodec();

  /// 编码为 pretty JSON 文本（UTF-8）。
  ///
  /// **版本前置校验（r 修复）**：调用方若构造了超出支持范围的 bundle，
  /// encode 会正常输出，但对端 decode 会直接拒绝 → "导出成功但无法导入"的
  /// 静默失败。此处与 decode 对称地做范围校验。
  String encode(SyncBundle bundle) {
    if (bundle.schemaVersion < SyncBundle.minSchemaVersion ||
        bundle.schemaVersion > SyncBundle.maxSchemaVersion) {
      throw ArgumentError.value(
        bundle.schemaVersion,
        'bundle.schemaVersion',
        '超出支持范围 ${SyncBundle.minSchemaVersion}..'
            '${SyncBundle.maxSchemaVersion}',
      );
    }
    return const JsonEncoder.withIndent('  ').convert(bundle.toJson());
  }

  /// 解码：校验 schema_version 与顶层结构；失败抛 [FormatException]。
  SyncBundle decode(String text) {
    // **剥离 UTF-8 BOM（r 修复）**：外部工具（Windows 编辑器/导出脚本）
    // 生成的 .json 若带 BOM，jsonDecode 会以 "Unexpected character" 抛错，
    // 用户侧只看到含义不明的"格式非法"。
    final normalized = text.startsWith('\uFEFF') ? text.substring(1) : text;
    if (normalized.trim().isEmpty) {
      throw const FormatException('同步包内容为空');
    }
    final decoded = jsonDecode(normalized);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('同步包顶层必须是 JSON 对象');
    }
    final rawVersion = decoded['schema_version'];
    if (rawVersion is! int) {
      throw const FormatException('同步包缺少合法的整数 schema_version');
    }
    if (rawVersion < SyncBundle.minSchemaVersion ||
        rawVersion > SyncBundle.maxSchemaVersion) {
      throw FormatException(
        '同步包 schema 版本 $rawVersion 不受支持'
        '（支持 ${SyncBundle.minSchemaVersion}..${SyncBundle.maxSchemaVersion}）',
      );
    }
    return SyncBundle.fromJson(decoded);
  }
}
