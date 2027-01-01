import 'package:simple_live_core/src/playback/local_flv_proxy.dart';
import 'package:test/test.dart';

void main() {
  FlvUpstreamTarget target(String url, {int expire = 3600}) =>
      FlvUpstreamTarget(url: url, headers: const {}, expireSeconds: expire);

  group('LocalFlvProxy.renew（外部控制器推送续期）', () {
    test('无活跃会话时只更新当前目标，返回 true', () async {
      final proxy = LocalFlvProxy(
        initialTarget: target('https://a/old.flv?expire=3600'),
        resolveNextTarget: () async => null,
        scheduleRefresh: false,
      );
      final ok = await proxy.renew(
        target('https://a/new.flv?expire=3600'),
      );
      expect(ok, isTrue);
      expect(proxy.activeTarget.url, 'https://a/new.flv?expire=3600');
      await proxy.close();
    });

    test('已关闭后 renew 返回 false（调用方据此降级直连）', () async {
      final proxy = LocalFlvProxy(
        initialTarget: target('https://a/old.flv?expire=3600'),
        resolveNextTarget: () async => null,
        scheduleRefresh: false,
      );
      await proxy.close();
      final ok = await proxy.renew(
        target('https://a/new.flv?expire=3600'),
      );
      expect(ok, isFalse);
    });

    test('scheduleRefresh=false 时不依赖内部定时器（构造可正常创建）', () {
      final proxy = LocalFlvProxy(
        initialTarget: target('https://a/old.flv?expire=3600'),
        resolveNextTarget: () async => null,
        scheduleRefresh: false,
      );
      expect(proxy.activeTarget.expireSeconds, 3600);
    });
  });
}
