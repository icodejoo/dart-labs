package com.flutter_rust_bridge.xvg;

import android.view.Surface;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** Owns the external textures of one Flutter engine. / 持有单个 Flutter 引擎的外部纹理。 */
public final class XvgPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
    /** Upper limit of one texture axis. / 单个纹理轴的上限。 */
    private static final int MAX_SIDE = 8192;
    /** Control channel shared with Dart. / 与 Dart 共用的控制通道。 */
    private static final String CHANNEL = "xvg/static_raster";
    /** Batch identifier in replies and events. / 回复及事件中的纹理组标识。 */
    private static final String BATCH_KEY = "batch";
    /** Surface generation in replies and events. / 回复及事件中的 Surface 代次。 */
    private static final String GENERATION_KEY = "generation";
    /** Engine texture registry. / 引擎的纹理注册表。 */
    private TextureRegistry textures;
    /** Engine control channel. / 引擎的控制通道。 */
    private MethodChannel channel;
    /** Surface groups currently owned by this engine. / 当前引擎持有的 Surface 组。 */
    private final Map<Long, Group> groups = new HashMap<>();

    /** Registers on the engine's platform thread. / 在引擎平台线程注册。 */
    @Override public void onAttachedToEngine(FlutterPluginBinding binding) {
        textures = binding.getTextureRegistry();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    /** Releases all groups before disconnecting the channel. / 断开通道前释放所有纹理组。 */
    @Override public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        for (long id : new ArrayList<>(groups.keySet())) release(id);
    }

    /** Dispatches texture operations on the platform thread. / 在平台线程分发纹理操作。 */
    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        switch (call.method) {
            case "create":
                Integer width = call.argument("width");
                Integer height = call.argument("height");
                Integer rows = call.argument("rows");
                if (width == null || height == null || rows == null ||
                    width < 1 || width > MAX_SIDE || height < 1 || height > MAX_SIDE ||
                    rows < 1 || rows > height) {
                    result.error("xvg_texture_size", "Invalid SVG texture dimensions", null);
                    return;
                }
                try {
                    result.success(create(width, height, rows));
                } catch (RuntimeException | LinkageError failure) {
                    result.error("xvg_texture_create", failure.getMessage(), null);
                }
                break;
            case "release":
                if (call.arguments instanceof Number) release(((Number) call.arguments).longValue());
                result.success(null);
                break;
            default:
                result.notImplemented();
        }
    }

    /** Creates fixed-height bands and installs their native windows. / 创建固定高度条带并安装原生窗口。 */
    private Map<String, Object> create(int width, int height, int rows) {
        System.loadLibrary("xvg");
        int count = (height + rows - 1) / rows;
        long id = nativeCreate(count);
        if (id == 0) throw new IllegalStateException("Could not register SVG texture bands");
        Group group = new Group(count);
        groups.put(id, group);
        try {
            List<Long> ids = new ArrayList<>(count);
            for (int index = 0; index < count; index++) {
                final int band = index;
                TextureRegistry.SurfaceProducer producer =
                    textures.createSurfaceProducer(TextureRegistry.SurfaceLifecycle.resetInBackground);
                group.producers.add(producer);
                ids.add(producer.id());
                producer.setSize(width, Math.min(rows, height - index * rows));
                producer.setCallback(new TextureRegistry.SurfaceProducer.Callback() {
                    /** Installs the replacement and identifies its generation. / 安装替换窗口并发布代次。 */
                    @Override public void onSurfaceAvailable() {
                        if (groups.get(id) != group) return;
                        install(id, group, band, producer.getSurface());
                        if (group.created && group.ready()) {
                            Map<String, Long> event = new HashMap<>();
                            event.put(BATCH_KEY, id);
                            event.put(GENERATION_KEY, group.generation);
                            channel.invokeMethod("available", event);
                        }
                    }

                    /** Clears the obsolete native reference before cleanup. / 回收前清除已失效的原生引用。 */
                    @Override public void onSurfaceCleanup() {
                        if (groups.get(id) == group) install(id, group, band, null);
                    }
                });
                install(id, group, index, producer.getSurface());
            }
            group.created = true;
            Map<String, Object> reply = new HashMap<>();
            reply.put(BATCH_KEY, id);
            reply.put("textures", ids);
            reply.put(GENERATION_KEY, group.generation);
            return reply;
        } catch (RuntimeException | Error failure) {
            release(id);
            throw failure;
        }
    }

    /** Updates the native reference and advances this group's generation. / 更新原生引用并推进组代次。 */
    private void install(long id, Group group, int index, Surface surface) {
        nativeSurface(id, index, surface);
        group.available[index] = surface != null;
        group.generation++;
    }

    /** Detaches the group before producer callbacks can observe disposal. / 释放生产者前移除纹理组。 */
    private void release(long id) {
        Group group = groups.remove(id);
        if (group == null) return;
        nativeRelease(id);
        for (TextureRegistry.SurfaceProducer producer : group.producers) producer.release();
    }

    /** Tracks all Surface producers belonging to one bitmap. / 跟踪一张位图对应的 Surface。 */
    private static final class Group {
        /** Texture producers in band order. / 按条带排序的纹理生产者。 */
        final List<TextureRegistry.SurfaceProducer> producers;
        /** Availability of the current windows. / 当前窗口的可用状态。 */
        final boolean[] available;
        /** Tracks changes since creation. / 跟踪自创建以来的窗口变动。 */
        long generation;
        /** Whether Dart can identify this group. / Dart 是否已获取组编号。 */
        boolean created;

        /** Initializes the required band slots. / 初始化所需的条带槽。 */
        Group(int count) {
            producers = new ArrayList<>(count);
            available = new boolean[count];
        }

        /** Checks all bands before notifying Dart. / 通知 Dart 前检查全部条带。 */
        boolean ready() {
            for (boolean band : available) if (!band) return false;
            return true;
        }
    }

    /** Allocates a native group. / 分配原生纹理组。 */
    private native long nativeCreate(int count);
    /** Updates a native window. / 更新原生窗口。 */
    private native void nativeSurface(long id, int index, Surface surface);
    /** Releases the native group. / 释放原生纹理组。 */
    private native void nativeRelease(long id);
}
