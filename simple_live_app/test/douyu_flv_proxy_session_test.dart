import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 斗鱼 FLV 无缝代理的会话生命周期：
/// - 启动成功后播放器拿到本机地址；
/// - 无活跃连接时 renew 只更新目标并返回 true（下次 GET 生效）；
/// - 关闭后 renew 返回 false，控制器据此降级直连；
/// - 关闭后可重新 start（换房/换线/退房后重建，端口不泄漏）。
void main() {
  FlvUpstreamTarget target(String url) => FlvUpstreamTarget(
        url: url,
        headers: const {},
        expireSeconds: 3600,
      );

  late DouyuFlvProxySession session;

  setUp(() {
    session = DouyuFlvProxySession(
      resolveNextTarget: () async => target('https://a/new.flv?expire=3600'),
      onTargetSwitched: (_) {},
    );
  });

  tearDown(() async {
    await session.close();
  });

  test('start 返回 loopback 地址且标记活跃', () async {
    final uri = await session.start(
      url: 'https://a/old.flv?expire=3600',
      headers: const {'User-Agent': 'x'},
      expireSeconds: 3600,
    );
    expect(uri, isNotNull);
    expect(uri, startsWith('http://127.0.0.1:'));
    expect(session.isActive, isTrue);
  });

  test('无活跃连接时 renew 成功并更新目标', () async {
    await session.start(
      url: 'https://a/old.flv?expire=3600',
      expireSeconds: 3600,
    );
    final ok = await session.renew(target('https://a/new.flv?expire=3600'));
    expect(ok, isTrue);
    expect(session.isActive, isTrue);
  });

  test('关闭后 renew 返回 false（触发直连降级）', () async {
    await session.start(
      url: 'https://a/old.flv?expire=3600',
      expireSeconds: 3600,
    );
    await session.close();
    expect(session.isActive, isFalse);
    final ok = await session.renew(target('https://a/new.flv?expire=3600'));
    expect(ok, isFalse);
  });

  test('关闭后可重新 start，模拟换房/换线重建', () async {
    final first = await session.start(
      url: 'https://a/old.flv?expire=3600',
      expireSeconds: 3600,
    );
    expect(first, isNotNull);
    await session.close();

    final second = await session.start(
      url: 'https://b/room.flv?expire=3600',
      expireSeconds: 3600,
    );
    expect(second, isNotNull);
    expect(session.isActive, isTrue);
    // 两次端口不同，说明旧服务已释放、新服务独立绑定。
    expect(second, isNot(equals(first)));
  });

  test('连续 close 幂等不抛错', () async {
    await session.start(
      url: 'https://a/old.flv?expire=3600',
      expireSeconds: 3600,
    );
    await session.close();
    await session.close();
    expect(session.isActive, isFalse);
  });
}
