package com.godot.game;

/** JVM test for the exact [x0..x63, y0..y63] encoder input. */
public final class FutoSwipeFeaturesTest {
    public static void main(String[] args) {
        float[] result = FutoSwipeFeatures.resample(new float[]{0,0, 0,0, 0.25f,0, 0.25f,0.75f});
        if (result == null || result.length != 128 || result[0] != 0 || result[63] != .25f
                || result[64] != 0 || result[127] != .75f || Math.abs(result[85] - 1f/12) > 1e-6f)
            throw new AssertionError("Arc-length resampling must skip repeated points and retain both ends");
        if (FutoSwipeFeatures.resample(new float[]{0,0,0,0}) != null
                || FutoSwipeFeatures.resample(new float[]{0,0,Float.NaN,1}) != null
                || FutoSwipeFeatures.resample(new float[]{0,0,1,1,1}) != null)
            throw new AssertionError("Malformed and stationary paths must not run inference");
        System.out.println("FUTO encoder feature tests passed");
    }
}
