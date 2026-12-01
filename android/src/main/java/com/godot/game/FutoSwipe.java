package com.godot.game;

import android.content.Context;
import android.util.Log;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import org.pytorch.executorch.DType;
import org.pytorch.executorch.EValue;
import org.pytorch.executorch.Module;
import org.pytorch.executorch.Tensor;

/** Offline, single-worker encoder and ranker for the Nightfall VR keyboard. */
final class FutoSwipe {
    private static final String TAG = "NightfallFutoSwipe";
    private static final int T = FutoSwipeFeatures.SAMPLES;
    private static final String ASSETS = "nightfall_swipe/";
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor(task -> {
        Thread thread = new Thread(task, "NightfallFutoSwipe");
        thread.setDaemon(true);
        return thread;
    });
    // Module and the native trie/beam belong exclusively to WORKER.
    private static Module module;
    private static Mask mask;
    private static volatile int status;
    private static boolean started;
    private static Future<String> job;
    private static int lastTicket;

    private FutoSwipe() {}

    static synchronized void warmUp(Context context) {
        if (started || context == null) return;
        started = true;
        WORKER.execute(() -> {
            try {
                System.loadLibrary("nightfall_swipe_rank");
                if (!nativeLoadVocabulary(copyAsset(context, "en_frequency.txt").getPath()))
                    throw new IOException("Could not load the shared swipe vocabulary");
                module = Module.load(copyAsset(context, "encoder.pte").getPath(), Module.LOAD_MODE_FILE, 1);
                module.loadMethod("forward");
                mask = new Mask();
                status = 1;
                Log.i(TAG, "Offline encoder and trie ready");
            } catch (IOException | RuntimeException | LinkageError failure) {
                status = -1;
                Log.w(TAG, "Offline encoder unavailable", failure);
            }
        });
    }

    static int status() { return status; }

    /** Must not enqueue indefinitely when new input invalidates an earlier stroke. */
    static synchronized int submit(String stroke) {
        if (status != 1 || stroke.length() > 24000 || (job != null && !job.isDone())) return 0;
        if (++lastTicket <= 0) lastTicket = 1;
        job = WORKER.submit(() -> decode(stroke));
        return lastTicket;
    }

    /** A dot means in flight; an empty string means no result. */
    static synchronized String take(int ticket) {
        if (job == null || ticket != lastTicket) return "";
        if (!job.isDone()) return ".";
        try {
            return job.get();
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            return "";
        } catch (java.util.concurrent.ExecutionException failure) {
            Log.w(TAG, "Encoder worker failed", failure);
            return "";
        } finally {
            job = null;
        }
    }

    private static String decode(String stroke) {
        try {
            JSONObject packet = new JSONObject(stroke);
            JSONArray points = packet.getJSONArray("points");
            if (points.length() < 2 || points.length() > FutoSwipeFeatures.MAX_POINTS) return "";
            float[] features = FutoSwipeFeatures.resample(unpack(points));
            if (features == null) return "";
            JSONArray keys = packet.getJSONArray("keys");
            if (keys.length() != 26) return "";
            float[] layout = Arrays.copyOf(unpack(keys), 2*T);
            EValue[] output = module.forward(
                    EValue.from(Tensor.fromBlob(features, new long[]{1,2,T})),
                    EValue.from(Tensor.fromBlob(layout, new long[]{1,T,2})), EValue.from(mask));
            if (output.length == 0 || !output[0].isTensor()) return "";
            Tensor tensor = output[0].toTensor();
            // The upstream output has 64 key slots + one blank per frame.
            if (!Arrays.equals(tensor.shape(), new long[]{1,32,T+1})) return "";
            float[] logits = tensor.getDataAsFloatArray();
            float[] compact = new float[32*27];
            for (int row = 0; row < 32; ++row) {
                System.arraycopy(logits, row * (T+1), compact, row * 27, 26);
                compact[row * 27 + 26] = logits[row * (T+1) + T];
            }
            return nativeRank(compact);
        } catch (JSONException invalid) {
            return "";
        } catch (RuntimeException | LinkageError failure) {
            status = -1;
            Log.w(TAG, "Offline inference failed; using Nightfall recognizer", failure);
            return "";
        }
    }

    private static float[] unpack(JSONArray list) throws JSONException {
        float[] xy = new float[list.length() * 2];
        for (int i = 0; i < list.length(); ++i) {
            JSONArray pair = list.getJSONArray(i);
            if (pair.length() != 2) throw new JSONException("Expected a coordinate pair");
            for (int j = 0; j < 2; ++j) {
                double value = pair.getDouble(j);
                if (!Double.isFinite(value) || Math.abs(value) > 2) throw new JSONException("Invalid coordinate");
                xy[2*i + j] = (float)value;
            }
        }
        return xy;
    }

    private static File copyAsset(Context context, String name) throws IOException {
        File directory = new File(context.getCacheDir(), "nightfall_swipe");
        if (!directory.isDirectory() && !directory.mkdirs()) throw new IOException("No swipe cache directory");
        File target = new File(directory, name);
        try (InputStream input = context.getAssets().open(ASSETS + name);
             FileOutputStream output = new FileOutputStream(target)) {
            byte[] buffer = new byte[16384];
            for (int length; (length = input.read(buffer)) != -1;) output.write(buffer, 0, length);
        }
        return target;
    }

    // ExecuTorch 1.6's Tensor.fromBlob has no bool[] overload. The JNI API
    // reads the dtype, shape and direct data buffer from a Tensor instance.
    private static final class Mask extends Tensor {
        private final ByteBuffer bytes = ByteBuffer.allocateDirect(T);
        Mask() {
            super(new long[]{1,T});
            for (int i = 0; i < 26; ++i) bytes.put(i, (byte)1);
        }
        @Override public DType dtype() { return DType.BOOL; }
        @Override public ByteBuffer getRawDataBuffer() { return bytes; }
    }

    private static native boolean nativeLoadVocabulary(String path);
    private static native String nativeRank(float[] logProbabilities);
}
