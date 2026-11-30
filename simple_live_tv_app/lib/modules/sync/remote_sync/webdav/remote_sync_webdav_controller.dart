import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:simple_live_tv_app/app/app_style.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:get/get.dart';
import 'package:simple_live_tv_app/app/app_focus_node.dart';
import 'package:simple_live_tv_app/widgets/button/highlight_button.dart';
import 'package:simple_live_tv_app/services/bilibili_account_service.dart';
import 'package:simple_live_tv_app/services/douyu_account_service.dart';
import 'package:simple_live_tv_app/services/douyin_account_service.dart';
import 'package:simple_live_tv_app/services/huya_account_service.dart';
import 'package:simple_live_tv_app/app/log.dart';
import 'package:simple_live_tv_app/app/utils.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/services/db_service.dart';

class RemoteSyncWebDAVController extends GetxController {
  var statusMsg = "".obs;

  /// 当前正在做什么（连接测试 / 上传 / 恢复），页面用它显示进度文案
  var loadingMsg = "".obs;

  static const String kWebDAVUri = "WebDAVUri";
  static const String kWebDAVUser = "WebDAVUser";
  static const String kWebDAVPassword = "kWebDAVPassword";
  static const String kWebDAVLastUploadTime = "kWebDAVLastUploadTime";
  static const String kWebDAVLastRecoverTime = "kWebDAVLastRecoverTime";

  var passwordVisible = true.obs;
  var isSyncFollows = true.obs;
  var isSyncHistories = true.obs;
  
  late DAVClient davClient;
  var user = "--".obs;
  var lastRecoverTime = "--".obs;
  var lastUploadTime = "--".obs;
  var notLogin = true.obs;
  var isLoading = false.obs;

  @override
  void onInit() {
    doWebDAVInit();
    super.onInit();
  }

  void doWebDAVInit() {
    var uri = LocalStorageService.instance.getValue(kWebDAVUri, "");
    if (uri.isEmpty) {
      notLogin.value = true;
    } else {
      user.value = LocalStorageService.instance.getValue(kWebDAVUser, "");
      var password = LocalStorageService.instance.getValue(kWebDAVPassword, "");
      davClient = DAVClient(uri, user.value, password);
      
      lastRecoverTime.value = Utils.parseTime(DateTime.fromMillisecondsSinceEpoch(LocalStorageService.instance.getValue(kWebDAVLastRecoverTime, DateTime.now().millisecondsSinceEpoch)));
      lastUploadTime.value = Utils.parseTime(DateTime.fromMillisecondsSinceEpoch(LocalStorageService.instance.getValue(kWebDAVLastUploadTime, DateTime.now().millisecondsSinceEpoch)));
      checkIsLogin();
    }
  }

  Future<void> checkIsLogin() async {
    try {
      bool value = await davClient.pingCompleter.future;
      notLogin.value = !value;
    } catch (e) {
      notLogin.value = true;
    }
  }

  /// 保存并连接：先拿临时客户端验证，验证通过才落盘（填错的配置不顶掉能用的配置）
  Future<void> saveConfig(String uri, String user, String pass) async {
    if (uri.trim().isEmpty) {
      Get.snackbar("提示", "服务器地址不能为空");
      return;
    }
    if (isLoading.value) {
      return;
    }
    isLoading.value = true;
    loadingMsg.value = "正在测试连接...";
    statusMsg.value = "";
    try {
      var candidate = DAVClient(uri.trim(), user.trim(), pass.trim());
      bool isOk = await candidate.pingCompleter.future;
      if (isOk) {
        davClient = candidate;
        LocalStorageService.instance.setValue(kWebDAVUri, uri.trim());
        LocalStorageService.instance.setValue(kWebDAVUser, user.trim());
        LocalStorageService.instance.setValue(kWebDAVPassword, pass.trim());
        // 形参 user 遮蔽了同名字段，这里显式写 this.user
        this.user.value = user.trim();
        notLogin.value = false;
      } else {
        notLogin.value = true;
        Get.snackbar("连接失败",
            candidate.lastError ?? "请检查地址、账号或密码是否正确",
            backgroundColor: Colors.red);
      }
    } catch (e) {
      notLogin.value = true;
      Get.snackbar("连接异常", "$e", backgroundColor: Colors.red);
    } finally {
      isLoading.value = false;
      loadingMsg.value = "";
    }
  }

  Future<void> backup() async {
    if (isLoading.value) {
      return;
    }
    isLoading.value = true;
    loadingMsg.value = "正在上传备份...";
    statusMsg.value = "";
    try {
      
      final remoteTime = await davClient.getRemoteFileMTime();
      if (remoteTime != null) {
        final localUpload = LocalStorageService.instance.getValue(kWebDAVLastUploadTime, 0);
        final localRecover = LocalStorageService.instance.getValue(kWebDAVLastRecoverTime, 0);
        final localMax = localUpload > localRecover ? localUpload : localRecover;
        
        if (remoteTime.millisecondsSinceEpoch > localMax + 60000) {
          final confirm = await Get.dialog<bool>(
            AlertDialog(
              title: const Text("冲突警告"),
              content: Text("云端备份时间较新 (${Utils.parseTime(remoteTime)})\n继续上传将覆盖云端备份，是否继续？"),
              actions: [
                TextButton(onPressed: () => Get.back(result: false), child: const Text("取消")),
                TextButton(onPressed: () => Get.back(result: true), child: const Text("覆盖上传", style: TextStyle(color: Colors.red))),
              ],
            ),
          );
          if (confirm != true) {
            isLoading.value = false;
            return;
          }
        }
      }

      
      final archive = Archive();
      int followCount = 0;
      int historyCount = 0;
      
      if (isSyncFollows.value) {
        final follows = DBService.instance.followBox.values.map((e) => e.toJson()).toList();
        followCount = follows.length;
        final followBytes = utf8.encode(jsonEncode(follows));
        archive.addFile(ArchiveFile('SimpleLive_follows.json', followBytes.length, followBytes));
        
        final tags = DBService.instance.followTagBox.values.map((e) => e.toJson()).toList();
        final tagBytes = utf8.encode(jsonEncode(tags));
        archive.addFile(ArchiveFile('SimpleLive_tags.json', tagBytes.length, tagBytes));
      }

      if (isSyncHistories.value) {
        final histories = DBService.instance.historyBox.values.map((e) => e.toJson()).toList();
        historyCount = histories.length;
        final historyBytes = utf8.encode(jsonEncode(histories));
        archive.addFile(ArchiveFile('SimpleLive_histories.json', historyBytes.length, historyBytes));
      }

      
      // 播放参数（清晰度/线路/解码开关等）单独存一份，带端标识
      final prefBytes = utf8.encode(
        jsonEncode(PlayerMemory.instance.toBackupJson()),
      );
      archive.addFile(
          ArchiveFile('SimpleLive_player_prefs.json', prefBytes.length, prefBytes));

      final metaData = {
        "timestamp": DateTime.now().toIso8601String(),
        "device": "simple_live_tv_app",
        "followCount": followCount,
        "historyCount": historyCount,
      };
      final metaBytes = utf8.encode(jsonEncode(metaData));
      archive.addFile(ArchiveFile('backup_info.json', metaBytes.length, metaBytes));
      
      final accounts = <String, String>{};
      // 优先读内存中的服务实例，避免“内存有值、本地存储为空”时备份不到账号
      String pick(String stored, String memory) =>
          memory.isNotEmpty ? memory : stored;

      final bili = pick(
        LocalStorageService.instance.getValue(LocalStorageService.kBilibiliCookie, ""),
        BiliBiliAccountService.instance.cookie,
      );
      if (bili.isNotEmpty) accounts["bilibili"] = bili;
      final douyin = pick(
        LocalStorageService.instance.getValue(LocalStorageService.kDouyinCookie, ""),
        DouyinAccountService.instance.cookie,
      );
      if (douyin.isNotEmpty) {
        accounts["douyin"] = douyin;
        LocalStorageService.instance.setValue(LocalStorageService.kDouyinCookie, douyin);
      }
      // 斗鱼：整条登录 Cookie 优先（acf_uid/acf_auth/dy_auth），
      // 旧字段 kDouyuAuth 只有 dy_auth，作为兜底
      var douyu = LocalStorageService.instance
          .getValue(LocalStorageService.kDouyuCookie, "");
      if (douyu.isEmpty) {
        douyu = DouyuAccountService.instance.cookie;
      }
      if (douyu.isEmpty) {
        douyu = LocalStorageService.instance
            .getValue(LocalStorageService.kDouyuAuth, "");
      }
      if (douyu.isEmpty) {
        douyu = DouyuAccountService.instance.auth;
      }
      if (douyu.isNotEmpty) accounts["douyu"] = douyu;
      final huya = pick(
        LocalStorageService.instance.getValue(LocalStorageService.kHuyaCookie, ""),
        HuyaAccountService.instance.cookie,
      );
      if (huya.isNotEmpty) {
        accounts["huya"] = huya;
        LocalStorageService.instance.setValue(LocalStorageService.kHuyaCookie, huya);
      }
      final ks = LocalStorageService.instance.getValue(LocalStorageService.kKuaishouCookie, "");
      if (ks.isNotEmpty) accounts["kuaishou"] = ks;

      if (accounts.isNotEmpty) {
        final accountBytes = utf8.encode(jsonEncode(accounts));
        archive.addFile(ArchiveFile('SimpleLive_accounts.json', accountBytes.length, accountBytes));
      }


      
      final zipData = ZipEncoder().encode(archive);
      await davClient.backup(Uint8List.fromList(zipData));
      
      lastUploadTime.value = Utils.parseTime(DateTime.now());
      LocalStorageService.instance.setValue(kWebDAVLastUploadTime, DateTime.now().millisecondsSinceEpoch);
      statusMsg.value = "✅ 备份上传成功";
      Future.delayed(const Duration(seconds: 3), () => statusMsg.value = "");
    } catch (e, st) {
      Log.e("WebDAV Backup Error: $e", st);
      statusMsg.value = "❌ 备份上传失败: $e";
    } finally {
      isLoading.value = false;
      loadingMsg.value = "";
    }
  }

  Future<void> recovery() async {
    if (isLoading.value) {
      return;
    }
    isLoading.value = true;
    loadingMsg.value = "正在读取云端备份...";
    statusMsg.value = "";
    try {
      
      final zipData = await davClient.recovery();
      final archive = ZipDecoder().decodeBytes(zipData);

      
      int remoteFollowCount = 0;
      int remoteHistoryCount = 0;
      final Set<String> remoteFollowIds = {};
      final Set<String> remoteHistoryIds = {};

      for (final file in archive) {
        final fileContent = utf8.decode(file.content as List<int>);
        if (file.name == 'backup_info.json') {
          final metaJson = jsonDecode(fileContent);
          remoteFollowCount = metaJson['followCount'] ?? 0;
          remoteHistoryCount = metaJson['historyCount'] ?? 0;
        } else if (file.name == 'SimpleLive_follows.json') {
          final dynamic decodedData = jsonDecode(fileContent);
          final List<dynamic> list;
          if (decodedData is List) {
            list = decodedData;
          } else if (decodedData is Map<String, dynamic>) {
            list = (decodedData['data'] ?? decodedData['list'] ?? [decodedData]) as List<dynamic>;
          } else {
            list = [];
          }
          remoteFollowIds.addAll(list.map((e) => e['id'].toString()));
          remoteFollowCount = remoteFollowIds.length;
        } else if (file.name == 'SimpleLive_histories.json') {
          final dynamic decodedData = jsonDecode(fileContent);
          final List<dynamic> list;
          if (decodedData is List) {
            list = decodedData;
          } else if (decodedData is Map<String, dynamic>) {
            list = (decodedData['data'] ?? decodedData['list'] ?? [decodedData]) as List<dynamic>;
          } else {
            list = [];
          }
          remoteHistoryIds.addAll(list.map((e) => e['id'].toString()));
          remoteHistoryCount = remoteHistoryIds.length;
        }
      }

      
      final localFollowIds = DBService.instance.followBox.keys.map((e) => e.toString()).toSet();
      final localHistoryIds = DBService.instance.historyBox.keys.map((e) => e.toString()).toSet();
      final localFollowCount = localFollowIds.length;
      final localHistoryCount = localHistoryIds.length;

      
      final onlyLocalFollows = localFollowIds.difference(remoteFollowIds).length;
      final onlyRemoteFollows = remoteFollowIds.difference(localFollowIds).length;
      final onlyLocalHistories = localHistoryIds.difference(remoteHistoryIds).length;
      final onlyRemoteHistories = remoteHistoryIds.difference(localHistoryIds).length;

      final remoteTime = await davClient.getRemoteFileMTime();
      bool isTimeOlder = false;
      if (remoteTime != null) {
        final localUpload = LocalStorageService.instance.getValue(kWebDAVLastUploadTime, 0);
        final localRecover = LocalStorageService.instance.getValue(kWebDAVLastRecoverTime, 0);
        final localMax = localUpload > localRecover ? localUpload : localRecover;
        isTimeOlder = remoteTime.millisecondsSinceEpoch < localMax - 60000;
      }

      
      if (isTimeOlder || onlyLocalFollows > 0 || onlyLocalHistories > 0 || onlyRemoteFollows > 0 || onlyRemoteHistories > 0) {
        String msg = "⚠️ 云端备份与本地实际数据存在差异：\n\n";
        if (onlyLocalFollows > 0) msg += "【关注】本地独有 ${onlyLocalFollows} 个（恢复将丢失）\n";
        if (onlyRemoteFollows > 0) msg += "【关注】云端独有 ${onlyRemoteFollows} 个（恢复将增加）\n";
        if (onlyLocalHistories > 0) msg += "【历史】本地独有 ${onlyLocalHistories} 条（恢复将丢失）\n";
        if (onlyRemoteHistories > 0) msg += "【历史】云端独有 ${onlyRemoteHistories} 条（恢复将增加）\n";
        
        msg += "\n💡 汇总：\n本地共 ${localFollowCount} 个关注 / ${localHistoryCount} 条历史。\n云端共 ${remoteFollowCount} 个关注 / ${remoteHistoryCount} 条历史。\n\n继续恢复将完全覆盖本地数据，是否继续？";

        final cancelFocus = AppFocusNode();
        final confirmFocus = AppFocusNode();

        final confirm = await Get.dialog<bool>(
          Dialog(
            backgroundColor: const Color(0xFF222222),
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(borderRadius: AppStyle.radius16),
            child: Container(
              width: 800.w, 
              padding: EdgeInsets.symmetric(horizontal: 40.w, vertical: 32.w),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text("⚠️ 数据差异警告", style: AppStyle.titleStyleWhite.copyWith(fontSize: 32.w)),
                  AppStyle.vGap24,
                  Text(msg, style: AppStyle.textStyleWhite.copyWith(fontSize: 24.w, height: 1.5)),
                  AppStyle.vGap48,
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      HighlightButton(
                        focusNode: cancelFocus,
                        autofocus: true, 
                        text: "取消",
                        iconData: Icons.close,
                        onTap: () => Get.back(result: false),
                      ),
                      AppStyle.hGap48,
                      HighlightButton(
                        focusNode: confirmFocus,
                        text: "强制覆盖",
                        iconData: Icons.check,
                        onTap: () => Get.back(result: true),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );

        if (confirm != true) {
          isLoading.value = false;
          return;
        }
      }

      var prefsFromOtherLane = false;
      for (final file in archive) {
        final fileContent = file.content as List<int>;
        final jsonStr = utf8.decode(fileContent);
        final dynamic decodedRaw = jsonDecode(jsonStr);

        if (file.name == 'SimpleLive_player_prefs.json') {
          // 手机与电视的播放能力不同，另一端的播放偏好不覆盖本机
          if (decodedRaw is Map<String, dynamic>) {
            prefsFromOtherLane = !PlayerMemory.instance.applyBackupJson(decodedRaw);
          }
          continue;
        }

        if (file.name == 'SimpleLive_accounts.json') {
          final accounts = decodedRaw as Map<String, dynamic>;
          if (accounts['bilibili'] != null) {
            final cookie = accounts['bilibili'] as String;
            LocalStorageService.instance.setValue(LocalStorageService.kBilibiliCookie, cookie);
            try { Get.find<BiliBiliAccountService>().setCookie(cookie); } catch (_) {}
          }
          if (accounts['douyu'] != null) {
            final raw = accounts['douyu'] as String;
            try {
              Get.find<DouyuAccountService>().setAuth(raw);
            } catch (_) {
              LocalStorageService.instance.setValue(
                LocalStorageService.kDouyuCookie,
                DouyuAccountService.parseCookie(raw),
              );
              LocalStorageService.instance.setValue(
                LocalStorageService.kDouyuAuth,
                DouyuAccountService.parseAuth(raw),
              );
            }
          }
          if (accounts['douyin'] != null) {
            final cookie = accounts['douyin'] as String;
            LocalStorageService.instance.setValue(LocalStorageService.kDouyinCookie, cookie);
            try { Get.find<DouyinAccountService>().setCookie(cookie); } catch (_) {}
          }
          if (accounts['huya'] != null) {
            final cookie = accounts['huya'] as String;
            LocalStorageService.instance.setValue(LocalStorageService.kHuyaCookie, cookie);
            try { Get.find<HuyaAccountService>().setCookie(cookie); } catch (_) {}
          }
          if (accounts['kuaishou'] != null) LocalStorageService.instance.setValue(LocalStorageService.kKuaishouCookie, accounts['kuaishou']);
          continue;
        }

        final List<dynamic> list;
        if (decodedRaw is List) {
          list = decodedRaw;
        } else if (decodedRaw is Map<String, dynamic>) {
          list = (decodedRaw['data'] ?? decodedRaw['list'] ?? [decodedRaw]) as List<dynamic>;
        } else {
          list = [];
        }

        if (file.name == 'SimpleLive_follows.json') {
          DBService.instance.followBox.clear();
          for (final item in list) {
            try {
              await DBService.instance.followBox.put(item['id'], FollowUser.fromJson(item));
            } catch (e) { Log.e("Import Follow Error: $e", StackTrace.current); }
          }
          // 恢复后立刻通知关注页重建，否则页面还拿着恢复前的旧对象（备注为空的）
          EventBus.instance.emit(Constant.kUpdateFollow, 0);
        } else if (file.name == 'SimpleLive_tags.json') {
          DBService.instance.followTagBox.clear();
          for (final item in list) {
            try {
              await DBService.instance.followTagBox.put(item['id'], FollowUserTag.fromJson(item));
            } catch (e) { Log.e("Import Tag Error: $e", StackTrace.current); }
          }
        } else if (file.name == 'SimpleLive_histories.json') {
          DBService.instance.historyBox.clear();
          for (final item in list) {
            try {
              await DBService.instance.historyBox.put(item['id'], History.fromJson(item));
            } catch (e) { Log.e("Import History Error: $e", StackTrace.current); }
          }
        }
      }

      lastRecoverTime.value = Utils.parseTime(DateTime.now());
      LocalStorageService.instance.setValue(kWebDAVLastRecoverTime, DateTime.now().millisecondsSinceEpoch);
      statusMsg.value = prefsFromOtherLane
          ? "✅ 恢复成功（播放参数来自另一端，已跳过）"
          : "✅ 恢复成功，请重启应用生效";
      Future.delayed(const Duration(seconds: 5), () => statusMsg.value = "");
    } catch (e, st) {
      Log.e("WebDAV Recovery Error: $e", st);
      statusMsg.value = "❌ 恢复失败: $e";
    } finally {
      isLoading.value = false;
      loadingMsg.value = "";
    }
  }
}
