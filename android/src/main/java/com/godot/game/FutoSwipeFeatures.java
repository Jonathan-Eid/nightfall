package com.godot.game;

final class FutoSwipeFeatures {
    static final int SAMPLES = 64;
    static final int MAX_POINTS = 256;

    private FutoSwipeFeatures() {}

    /** Same arc-length sampling and channel order as the Nightfall FUTO preview. */
    static float[] resample(float[] xy) {
        int n = xy.length / 2;
        if (xy.length % 2 != 0 || n < 2 || n > MAX_POINTS) return null;
        for (float value : xy) if (!Float.isFinite(value) || Math.abs(value) > 2) return null;
        double[] distance = new double[n];
        for (int i = 1; i < n; ++i) {
            distance[i] = distance[i - 1] + Math.hypot(xy[2*i] - xy[2*i - 2], xy[2*i + 1] - xy[2*i - 1]);
        }
        double length = distance[n - 1];
        if (length < .001) return null;
        float[] output = new float[2 * SAMPLES];
        int right = 1;
        for (int i = 0; i < SAMPLES; ++i) {
            double at = i * length / (SAMPLES - 1);
            while (right < n - 1 && distance[right] <= at) ++right;
            double step = distance[right] - distance[right - 1];
            double t = step == 0 ? 1 : (at - distance[right - 1]) / step;
            for (int axis = 0; axis < 2; ++axis) {
                float left = xy[2*(right - 1) + axis];
                output[axis*SAMPLES + i] = (float)(left + t * (xy[2*right + axis] - left));
            }
        }
        return output;
    }
}
