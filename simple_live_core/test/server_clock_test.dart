import 'package:simple_live_core/simple_live_core.dart';
import 'package:test/test.dart';

/// 服务器时钟校正：签名里带时间的接口（斗鱼 tt、虎牙 seqid）靠它免疫设备时钟漂移
void main() {
  setUp(ServerClock.debugReset);
  tearDown(ServerClock.debugReset);

  final deviceNow = DateTime.utc(2026, 1, 1, 12, 0, 0);

  test('差在容差内不补，仍是设备时间', () {
    ServerClock.note(
      "www.douyu.com",
      "Thu, 01 Jan 2026 12:00:20 GMT",
      now: deviceNow,
    );
    expect(ServerClock.known("www.douyu.com"), isFalse);
    expect(ServerClock.now("www.douyu.com", now: deviceNow), deviceNow);
  });

  test('设备慢 5 分钟时，签名按服务器时间往前补', () {
    ServerClock.note(
      "www.douyu.com",
      "Thu, 01 Jan 2026 12:05:00 GMT",
      now: deviceNow,
    );
    expect(ServerClock.known("www.douyu.com"), isTrue);
    expect(
      ServerClock.now("www.douyu.com", now: deviceNow),
      DateTime.utc(2026, 1, 1, 12, 5, 0),
    );
  });

  test('设备快 3 分钟时，同样按服务器时间回拨', () {
    ServerClock.note(
      "www.huya.com",
      "Thu, 01 Jan 2026 11:57:00 GMT",
      now: deviceNow,
    );
    expect(
      ServerClock.now("www.huya.com", now: deviceNow),
      DateTime.utc(2026, 1, 1, 11, 57, 0),
    );
  });

  test('命中缓存时把 Age 加回去，别把缓存年龄当成时钟偏差', () {
    // Date 是 600 秒前写进缓存的，加回 Age 才是服务器此刻：12:10
    ServerClock.note(
      "www.douyu.com",
      "Thu, 01 Jan 2026 12:00:00 GMT",
      age: "600",
      now: deviceNow,
    );
    expect(
      ServerClock.now("www.douyu.com", now: deviceNow),
      DateTime.utc(2026, 1, 1, 12, 10, 0),
    );
  });

  test('Date 缺失或解析不了时安静忽略，退回设备时间', () {
    ServerClock.note("www.douyu.com", null, now: deviceNow);
    ServerClock.note("www.douyu.com", "not a date", now: deviceNow);
    expect(ServerClock.known("www.douyu.com"), isFalse);
    expect(ServerClock.now("www.douyu.com", now: deviceNow), deviceNow);
  });

  test('不同主机各记各的，互不串味', () {
    ServerClock.note(
      "www.douyu.com",
      "Thu, 01 Jan 2026 12:10:00 GMT",
      now: deviceNow,
    );
    expect(
      ServerClock.now("www.huya.com", now: deviceNow),
      deviceNow,
    );
    expect(
      ServerClock.now("www.douyu.com", now: deviceNow),
      DateTime.utc(2026, 1, 1, 12, 10, 0),
    );
  });
}
