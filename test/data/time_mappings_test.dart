import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/data/repositories/repository_mappings.dart';

/// 时间工具直接单测：锁定"字典序 = 时间序"这一核心不变式。
///
/// 该不变式是跨日拆分/重叠裁剪/LWW 的 SQL 字符串比较基础——一旦
/// `utcString` 输出宽度不稳（如 Dart `toIso8601String` 的变宽小数），
/// `'Z'`(0x5A) 会排在 `'.'`/数字 之前造成字典序反转，此处护栏必须守住。
class _MappingHost with RepositoryMappings {}

void main() {
  final m = _MappingHost();

  group('utcString 固定 6 位微秒', () {
    test('整秒/毫秒/微秒统一补到 6 位', () {
      expect(m.utcString(DateTime.utc(2026, 8, 10, 9)), '2026-08-10T09:00:00.000000Z');
      expect(
        m.utcString(DateTime.utc(2026, 8, 10, 9, 0, 0, 123)),
        '2026-08-10T09:00:00.123000Z',
      );
      expect(
        m.utcString(DateTime.utc(2026, 8, 10, 9, 0, 0, 0, 123456)),
        '2026-08-10T09:00:00.123456Z',
      );
    });

    test('字典序 = 时间序（跨毫秒/微秒边界）', () {
      final earlier = m.utcString(DateTime.utc(2026, 8, 10, 9, 0, 0)); // 整秒
      final later = m.utcString(
        DateTime.utc(2026, 8, 10, 9, 0, 0, 0, 1), // 1 微秒后
      );
      expect(earlier.compareTo(later), lessThan(0),
          reason: '固定宽度下字典序必须等于时间序');
      // 反向也成立
      final dayEnd = m.utcString(DateTime.utc(2026, 8, 10, 23, 59, 59, 999));
      final nextStart = m.utcString(DateTime.utc(2026, 8, 11));
      expect(dayEnd.compareTo(nextStart), lessThan(0));
    });

    test('本地→UTC 转换：显式断言固定 6 位期望串（不依赖环境时区）', () {
      // **确定性输入**：带显式 +08:00 偏移构造，期望值写成字面量。
      // 原实现用本地 DateTime + `original.toUtc()` 分量拼期望串——与被测逻辑
      // 同源（自证），且当 CI/开发机 TZ 恰为 UTC 时会退化为恒真断言
      //（漏掉 toUtc 也照样通过）。
      final original = DateTime.parse('2026-08-10T09:00:00.123456+08:00');
      expect(m.utcString(original), '2026-08-10T01:00:00.123456Z');
      // 反向对照：非 UTC 偏移确实被归一化（UTC 环境下原断言无法区分）。
      expect(
        m.utcString(DateTime.parse('2026-08-10T23:30:00.000001-05:00')),
        '2026-08-11T04:30:00.000001Z',
      );
    });

    test('round-trip：utcString → readUtc 绝对时刻不变', () {
      final original = DateTime(2026, 8, 10, 9, 0, 0, 123, 456); // 本地时区
      final restored = m.readUtc(m.utcString(original));
      expect(restored.isAtSameMomentAs(original), isTrue);
    });

    test('readUtc 接受非零时区偏移（归一为 UTC 时刻）', () {
      final parsed = m.readUtc('2026-08-10T01:00:00.123456+08:00');
      expect(
        parsed.isAtSameMomentAs(DateTime.utc(2026, 8, 9, 17, 0, 0, 123, 456)),
        isTrue,
        reason: '带偏移字符串应解析为对应 UTC 时刻',
      );
    });

    test('年份边界：9999/10000 字典序不变式失效的已知边界（护栏显式化）', () {
      // toIso8601String 对年份 >=10000 输出带符号的扩展年份（`+010000-...`，6 位补零），
      // 此时 '9999...' 与 '+010000...' 字典序反转（'+' 0x2B < '9' 0x39）。
      // 业务时间不会触及（远 future 哨兵用 maxDateTime 而非此格式），此处仅
      // 显式记录该已知边界，防止未来误用。
      final year9999 = m.utcString(DateTime.utc(9999, 12, 31, 23, 59, 59));
      final year10000 = m.utcString(DateTime.utc(10000, 1, 1));
      expect(year9999, startsWith('9999-12-31T'));
      expect(year10000, startsWith('+010000-01-01T'));
      expect(year9999.endsWith('.000000Z'), isTrue);
      expect(year10000.endsWith('.000000Z'), isTrue);
    });
  });

  group('readUtc 严格校验', () {
    test('无时区偏移字符串抛错（防时间漂移）', () {
      expect(
        () => m.readUtc('2026-08-10T09:00:00'),
        throwsFormatException,
      );
    });

    test('readNullableUtc：null/空白返回 null，非法非空抛错', () {
      expect(m.readNullableUtc(null), isNull);
      expect(m.readNullableUtc('   '), isNull);
      expect(m.readNullableUtc(''), isNull);
      expect(() => m.readNullableUtc('not-a-date'), throwsFormatException);
      expect(() => m.readNullableUtc('2026-08-10T09:00:00'),
          throwsFormatException, reason: '无偏移同样拒绝');
    });
  });
}
