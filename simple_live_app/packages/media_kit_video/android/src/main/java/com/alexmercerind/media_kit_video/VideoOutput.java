/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved. Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Surface;

import java.lang.reflect.Method;
import java.util.HashSet;
import java.util.Locale;

import io.flutter.view.TextureRegistry;

/**
 * 本仓库对 media_kit_video 2.0.1 的唯一改动：Android 视频纹理从
 * TextureRegistry.SurfaceProducer（ImageReader）换回 TextureRegistry.SurfaceTextureEntry。
 *
 * 原因（真机日志：Mate 60 / 海思 kirin9000s / HarmonyOS 4.2）：
 * 兼容模式 vo=mediacodec_embed 要把 Surface 交给 MediaCodec 直出，海思的
 * OMX.hisi.video.decoder.avc 在带着 Surface 配置后 start() 直接抛
 * IllegalArgumentException("start failed")，也就是这块 ImageReader 表面它不收；
 * 换回 SurfaceTexture（ExoPlayer 在华为上一直走的老路）才有机会成立。
 *
 * 其余行为保持不变：只在拿到真实尺寸后才回调 onTextureUpdate（不让 wid 带着
 * 1x1 / 0x0 尺寸先进 mpv），dispose 时先释放 Surface 再延迟释放全局引用。
 */
public class VideoOutput {
    private static final String TAG = "VideoOutput";
    private static final Method newGlobalObjectRef;
    private static final Method deleteGlobalObjectRef;
    private static final HashSet<Long> deletedGlobalObjectRefs = new HashSet<>();
    private static final Handler handler = new Handler(Looper.getMainLooper());

    static {
        try {
            // com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper 随
            // media_kit_libs_android_video / media_kit_libs_android_audio 一并下发。
            Class<?> mediaKitAndroidHelperClass = Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper");
            newGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("newGlobalObjectRef", Object.class);
            deleteGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("deleteGlobalObjectRef", long.class);
            newGlobalObjectRef.setAccessible(true);
            deleteGlobalObjectRef.setAccessible(true);
        } catch (Throwable e) {
            Log.i("media_kit", "package:media_kit_libs_android_video missing. Make sure you have added it to pubspec.yaml.");
            throw new RuntimeException("Failed to initialize com.alexmercerind.media_kit_video.VideoOutput.");
        }
    }

    private long wid = 0;
    private int width = 0;
    private int height = 0;

    private final TextureUpdateCallback textureUpdateCallback;

    private final TextureRegistry.SurfaceTextureEntry surfaceTextureEntry;

    private final Surface surface;

    private final Object lock = new Object();

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback) {
        this.textureUpdateCallback = textureUpdateCallback;

        surfaceTextureEntry = textureRegistryReference.createSurfaceTexture();
        surface = new Surface(surfaceTextureEntry.surfaceTexture());
        try {
            wid = (long) newGlobalObjectRef.invoke(null, surface);
        } catch (Throwable e) {
            Log.e(TAG, "newGlobalObjectRef", e);
        }
    }

    public void dispose() {
        synchronized (lock) {
            try {
                surface.release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            try {
                surfaceTextureEntry.release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            try {
                textureUpdateCallback.onTextureUpdate(surfaceTextureEntry.id(), 0, width, height);
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            if (wid != 0) {
                final long widReference = wid;
                handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
            }
        }
    }

    public void setSurfaceSize(int width, int height) {
        setSurfaceSize(width, height, false);
    }

    private void setSurfaceSize(int width, int height, boolean force) {
        synchronized (lock) {
            if (width <= 0 || height <= 0) {
                return;
            }
            if (!force && this.width == width && this.height == height) {
                return;
            }
            this.width = width;
            this.height = height;
            try {
                surfaceTextureEntry.surfaceTexture().setDefaultBufferSize(width, height);
            } catch (Throwable e) {
                Log.e(TAG, "setDefaultBufferSize", e);
            }
            Log.i(TAG, String.format(Locale.ENGLISH, "onSurfaceAvailable %dx%d", width, height));
            textureUpdateCallback.onTextureUpdate(surfaceTextureEntry.id(), wid, width, height);
        }
    }

    private static void deleteGlobalObjectRef(long ref) {
        if (deletedGlobalObjectRefs.contains(ref)) {
            return;
        }
        if (deletedGlobalObjectRefs.size() > 100) {
            deletedGlobalObjectRefs.clear();
        }
        deletedGlobalObjectRefs.add(ref);
        try {
            deleteGlobalObjectRef.invoke(null, ref);
        } catch (Throwable e) {
            Log.e(TAG, "deleteGlobalObjectRef", e);
        }
    }
}
