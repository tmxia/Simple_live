import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/app/utils.dart';

/// 手机端纯逻辑测试基线（替代 Flutter 模板里那个 counter 测试）。
void main() {
  group('Utils.parseVersion', () {
    test('每段补足两位后拼接', () {
      expect(Utils.parseVersion('1.9'), 109);
      expect(Utils.parseVersion('1.10.2'), 11002);
      expect(Utils.parseVersion('2.0.0'), 20000);
    });
  });

  group('Utils.onlineToString', () {
    test('万级保留一位小数，万以下原样', () {
      expect(Utils.onlineToString(0), '0');
      expect(Utils.onlineToString(9999), '9999');
      expect(Utils.onlineToString(10000), '1.0万');
      expect(Utils.onlineToString(123456), '12.3万');
    });
  });

  group('Utils 正则格式', () {
    test('只认首尾斜杠且长度大于 2', () {
      expect(Utils.isRegexFormat('/abc/'), isTrue);
      expect(Utils.isRegexFormat('/a/'), isTrue);
      expect(Utils.isRegexFormat('//'), isFalse);
      expect(Utils.isRegexFormat('abc'), isFalse);
      expect(Utils.isRegexFormat('/abc'), isFalse);
      expect(Utils.isRegexFormat('abc/'), isFalse);
    });

    test('去掉首尾斜杠', () {
      expect(Utils.removeRegexFormat('/主播/'), '主播');
      expect(Utils.removeRegexFormat('/a.*b/'), 'a.*b');
    });
  });

  group('Utils.parseFileSize', () {
    test('各档进位边界', () {
      expect(Utils.parseFileSize(0), '0 B');
      expect(Utils.parseFileSize(1023), '1023 B');
      expect(Utils.parseFileSize(1024), '1.00 KB');
      expect(Utils.parseFileSize(1024 * 1024), '1.00 MB');
      expect(Utils.parseFileSize(1024 * 1024 * 1024), '1.00 GB');
    });
  });
}
