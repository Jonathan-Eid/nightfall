package com.godot.game;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.graphics.ImageFormat;
import android.graphics.Rect;
import android.graphics.YuvImage;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Diagnostic: can Nightfall read the Quest passthrough cameras (Camera2, horizonos.permission.HEADSET_CAMERA)
 * while it is the immersive app, including during PCVR? Opens the two passthrough RGB cameras for a fixed
 * duration, counts delivered frames, saves a few JPEG stereo pairs plus the factory calibration, and logs a
 * summary under the HeadsetCamera tag. Nothing leaves the headset.
 *
 * Trigger (adb only; the receiver requires android.permission.DUMP, which the shell holds and apps do not):
 *   adb shell pm grant app.nightfall.quest horizonos.permission.HEADSET_CAMERA
 *   adb shell am broadcast -a app.nightfall.quest.HEADSET_CAMERA_PROBE --ef seconds 10 --ei size 1280
 * Output: /sdcard/Android/data/app.nightfall.quest/files/headset-camera/cap-<ms>/ (meta.json, DONE, *.jpg).
 */
public final class HeadsetCameraProbe {
	static final String TAG = "HeadsetCamera";
	static final String PERMISSION = "horizonos.permission.HEADSET_CAMERA";
	static final String ACTION = "app.nightfall.quest.HEADSET_CAMERA_PROBE";
	static final CameraCharacteristics.Key<Byte> SOURCE =
			new CameraCharacteristics.Key<>("com.meta.extra_metadata.camera_source", Byte.class);
	static final CameraCharacteristics.Key<Byte> POSITION =
			new CameraCharacteristics.Key<>("com.meta.extra_metadata.position", Byte.class);
	private static final Object LOCK = new Object();
	private static boolean registered = false;
	private static volatile String status = "idle";
	private static HeadsetCameraProbe running = null;

	private final Context context;
	private final float seconds;
	private final int size;
	private final int stills;
	private final File outDir;
	private final JSONObject meta = new JSONObject();
	private final List<CameraDevice> devices = Collections.synchronizedList(new ArrayList<>());
	private final List<HandlerThread> threads = new ArrayList<>();
	private Handler control;
	private int pending = 0;
	private boolean finished = false;

	private HeadsetCameraProbe(Context context, float seconds, int size, int stills) {
		this.context = context;
		this.seconds = seconds;
		this.size = size;
		this.stills = stills;
		File base = context.getExternalFilesDir(null);
		outDir = new File(new File(base, "headset-camera"), "cap-" + System.currentTimeMillis());
	}

	/** Registers the adb-only trigger once per process. */
	public static void register(Context appContext) {
		synchronized (LOCK) {
			if (registered) return;
			registered = true;
		}
		BroadcastReceiver receiver = new BroadcastReceiver() {
			@Override public void onReceive(Context c, Intent intent) {
				float s = intent.getFloatExtra("seconds", 10f);
				int px = intent.getIntExtra("size", 1280);
				int n = intent.getIntExtra("stills", 3);
				DiagnosticLog.info(TAG, "probe requested: " + start(appContext, s, px, n));
			}
		};
		try {
			appContext.registerReceiver(receiver, new IntentFilter(ACTION), android.Manifest.permission.DUMP,
					null, Context.RECEIVER_EXPORTED);
		} catch (RuntimeException error) {
			DiagnosticLog.error(TAG, "could not register probe trigger", error);
		}
	}

	/** Starts a capture; returns a short status string. Callable from GDScript through JavaClassWrapper. */
	public static String start(Context context, float seconds, int size, int stills) {
		if (context == null) return "no context";
		if (context.checkSelfPermission(PERMISSION) != PackageManager.PERMISSION_GRANTED) {
			status = "permission " + PERMISSION + " not granted";
			return status;
		}
		synchronized (LOCK) {
			if (running != null) return "already running";
			running = new HeadsetCameraProbe(context, Math.max(1f, Math.min(seconds, 120f)),
					Math.max(320, Math.min(size, 1280)), Math.max(0, Math.min(stills, 20)));
		}
		running.begin();
		return "started -> " + running.outDir;
	}

	public static String status() { return status; }

	private void say(String message) {
		status = message;
		DiagnosticLog.info(TAG, message);
	}

	private void begin() {
		HandlerThread thread = new HandlerThread("headset-camera");
		thread.start();
		threads.add(thread);
		control = new Handler(thread.getLooper());
		control.post(this::openAll);
		control.postDelayed(() -> finish("ok"), (long) (seconds * 1000) + 1500);
	}

	private static JSONArray array(float[] values) throws Exception {
		JSONArray out = new JSONArray();
		if (values != null) for (float v : values) out.put((double) v);
		return out;
	}

	private void openAll() {
		CameraManager manager = (CameraManager) context.getSystemService(Context.CAMERA_SERVICE);
		try {
			outDir.mkdirs();
			JSONArray cameras = new JSONArray();
			for (String id : manager.getCameraIdList()) {
				CameraCharacteristics c = manager.getCameraCharacteristics(id);
				Byte source = null, position = null;
				try { source = c.get(SOURCE); position = c.get(POSITION); } catch (RuntimeException ignored) { }
				if (source == null || source != 0 || position == null) continue;
				String side = position == 0 ? "left" : "right";
				JSONObject j = new JSONObject();
				j.put("id", id).put("camera", side).put("source", (int) source).put("position", (int) position);
				j.put("intrinsics_fx_fy_cx_cy_s", array(c.get(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION)));
				j.put("pose_translation", array(c.get(CameraCharacteristics.LENS_POSE_TRANSLATION)));
				j.put("pose_rotation_xyzw", array(c.get(CameraCharacteristics.LENS_POSE_ROTATION)));
				Integer reference = c.get(CameraCharacteristics.LENS_POSE_REFERENCE);
				j.put("pose_reference", reference == null ? JSONObject.NULL : reference);
				Rect active = c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
				j.put("active_array", active == null ? "" : active.flattenToString());
				Integer clock = c.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE);
				j.put("timestamp_source", clock == null ? JSONObject.NULL : clock);
				cameras.put(j);
				pending++;
				open(manager, id, side);
			}
			meta.put("cameras", cameras);
			meta.put("request", new JSONObject().put("w", size).put("h", size).put("seconds", (double) seconds));
			meta.put("frames", new JSONArray());
			if (pending == 0) finish("no passthrough cameras (source=0) visible to Nightfall");
			else say("opening " + pending + " passthrough cameras at " + size + "x" + size + " for " + seconds + " s");
		} catch (Exception error) {
			finish("start failed: " + error);
		}
	}

	private void open(CameraManager manager, String id, String side) throws Exception {
		ImageReader reader = ImageReader.newInstance(size, size, ImageFormat.YUV_420_888, 6);
		HandlerThread thread = new HandlerThread("headset-camera-" + side);
		thread.start();
		synchronized (threads) { threads.add(thread); }
		Handler handler = new Handler(thread.getLooper());
		final long[] first = {0}, last = {0};
		final int[] delivered = {0}, saved = {0};
		final long[] latencyNs = {0};
		final boolean[] reported = {false};
		final long stillEveryNs = (long) (seconds * 1e9 / Math.max(1, stills));
		reader.setOnImageAvailableListener(r -> {
			Image image = r.acquireNextImage();
			if (image == null) return;
			try {
				long ts = image.getTimestamp();
				if (delivered[0]++ == 0) first[0] = ts;
				last[0] = ts;
				latencyNs[0] += SystemClock.elapsedRealtimeNanos() - ts;
				boolean timeUp = ts - first[0] > (long) (seconds * 1e9);
				if (!timeUp && saved[0] < stills && ts - first[0] >= saved[0] * stillEveryNs) {
					String name = side + "_" + ts + ".jpg";
					writeJpeg(image, new File(outDir, name));
					JSONObject f = new JSONObject().put("file", name).put("camera", side).put("sensor_ts_ns", ts)
							.put("elapsed_realtime_ns", SystemClock.elapsedRealtimeNanos()).put("nano_time", System.nanoTime());
					synchronized (meta) { meta.getJSONArray("frames").put(f); }
					saved[0]++;
				}
				if (timeUp && delivered[0] > 1 && !reported[0]) {
					reported[0] = true;
					double fps = (delivered[0] - 1) / ((ts - first[0]) / 1e9);
					double lat = latencyNs[0] / 1e6 / delivered[0];
					synchronized (meta) {
						meta.put(side + "_delivered", delivered[0]).put(side + "_fps", fps).put(side + "_receipt_latency_ms", lat);
					}
					say(side + ": " + delivered[0] + " frames, " + String.format("%.1f", fps) + " fps, receipt latency "
							+ String.format("%.1f", lat) + " ms");
					cameraDone();
				}
			} catch (Exception error) {
				say(side + " frame error: " + error);
			} finally {
				image.close();
			}
		}, handler);
		manager.openCamera(id, new CameraDevice.StateCallback() {
			@Override public void onOpened(CameraDevice device) {
				devices.add(device);
				try {
					device.createCaptureSession(Collections.singletonList(reader.getSurface()), new CameraCaptureSession.StateCallback() {
						@Override public void onConfigured(CameraCaptureSession session) {
							try {
								CaptureRequest.Builder request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
								request.addTarget(reader.getSurface());
								session.setRepeatingRequest(request.build(), null, handler);
								say(side + " (camera " + id + ") streaming");
							} catch (Exception error) { finish(side + " request failed: " + error); }
						}
						@Override public void onConfigureFailed(CameraCaptureSession session) { finish(side + " configure failed"); }
					}, handler);
				} catch (Exception error) { finish(side + " session failed: " + error); }
			}
			@Override public void onDisconnected(CameraDevice device) { say(side + " disconnected"); device.close(); }
			@Override public void onError(CameraDevice device, int error) { finish(side + " camera error " + error); device.close(); }
		}, handler);
	}

	private static void writeJpeg(Image image, File out) throws Exception {
		int w = image.getWidth(), h = image.getHeight();
		byte[] nv21 = new byte[w * h * 3 / 2];
		Image.Plane[] p = image.getPlanes();
		ByteBuffer y = p[0].getBuffer();
		int yr = p[0].getRowStride(), yp = p[0].getPixelStride(), o = 0;
		for (int r = 0; r < h; r++) for (int c = 0; c < w; c++) nv21[o++] = y.get(r * yr + c * yp);
		ByteBuffer u = p[1].getBuffer(), v = p[2].getBuffer();
		int ur = p[1].getRowStride(), up = p[1].getPixelStride(), vr = p[2].getRowStride(), vp = p[2].getPixelStride();
		for (int r = 0; r < h / 2; r++) for (int c = 0; c < w / 2; c++) {
			nv21[o++] = v.get(r * vr + c * vp);
			nv21[o++] = u.get(r * ur + c * up);
		}
		try (FileOutputStream stream = new FileOutputStream(out)) {
			new YuvImage(nv21, ImageFormat.NV21, w, h, null).compressToJpeg(new Rect(0, 0, w, h), 88, stream);
		}
	}

	private synchronized void cameraDone() {
		if (--pending <= 0) finish("ok");
	}

	private synchronized void finish(String result) {
		if (finished) return;
		finished = true;
		synchronized (devices) { for (CameraDevice d : devices) d.close(); }
		try {
			synchronized (meta) { meta.put("status", result); }
			outDir.mkdirs();
			try (FileOutputStream f = new FileOutputStream(new File(outDir, "meta.json"))) { f.write(meta.toString(1).getBytes()); }
			try (FileOutputStream f = new FileOutputStream(new File(outDir, "DONE"))) { f.write(result.getBytes()); }
		} catch (Exception error) {
			DiagnosticLog.error(TAG, "could not write probe result", error);
		}
		say("DONE: " + result + " -> " + outDir);
		synchronized (threads) { for (HandlerThread t : threads) t.quitSafely(); }
		synchronized (LOCK) { running = null; }
	}
}
