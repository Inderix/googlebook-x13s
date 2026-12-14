package org.gbos.x13s.updater;

import android.content.Context;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.util.TypedValue;

/**
 * Material 3 Expressive dynamic color tokens & shape builders.
 * Pulls live Material You / Monet system tones on Android 14-17 with graceful fallbacks.
 */
public final class ExpressiveTheme {
    public final boolean isDark;
    public final int surface;
    public final int surfaceContainerLow;
    public final int surfaceContainer;
    public final int surfaceContainerHigh;
    public final int surfaceContainerHighest;
    public final int onSurface;
    public final int onSurfaceVariant;
    public final int outlineVariant;

    public final int primary;
    public final int onPrimary;
    public final int primaryContainer;
    public final int onPrimaryContainer;

    public final int secondaryContainer;
    public final int onSecondaryContainer;

    public final int tertiary;
    public final int onTertiary;
    public final int tertiaryContainer;
    public final int onTertiaryContainer;

    public final int error;
    public final int errorContainer;
    public final int onErrorContainer;

    public ExpressiveTheme(Context ctx) {
        int uiMode = ctx.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        this.isDark = (uiMode == Configuration.UI_MODE_NIGHT_YES);

        if (isDark) {
            surface                 = sysColor(ctx, android.R.color.system_neutral1_900, 0xFF111318);
            surfaceContainerLow     = blend(surface, 0xFFFFFFFF, 0.04f);
            surfaceContainer        = blend(surface, 0xFFFFFFFF, 0.07f);
            surfaceContainerHigh    = sysColor(ctx, android.R.color.system_neutral1_800, 0xFF232732);
            surfaceContainerHighest = blend(surfaceContainerHigh, 0xFFFFFFFF, 0.08f);
            onSurface               = sysColor(ctx, android.R.color.system_neutral1_100, 0xFFE3E6EE);
            onSurfaceVariant        = sysColor(ctx, android.R.color.system_neutral2_300, 0xFFB8C0CE);
            outlineVariant          = sysColor(ctx, android.R.color.system_neutral2_700, 0xFF3E4553);

            primary                 = sysColor(ctx, android.R.color.system_accent1_200, 0xFFA8C7FA);
            onPrimary               = sysColor(ctx, android.R.color.system_accent1_800, 0xFF062E6F);
            primaryContainer        = sysColor(ctx, android.R.color.system_accent1_700, 0xFF1F4287);
            onPrimaryContainer      = sysColor(ctx, android.R.color.system_accent1_100, 0xFFD3E3FD);

            secondaryContainer      = sysColor(ctx, android.R.color.system_accent2_700, 0xFF2D394E);
            onSecondaryContainer    = sysColor(ctx, android.R.color.system_accent2_100, 0xFFD7E3F8);

            tertiary                = sysColor(ctx, android.R.color.system_accent3_200, 0xFF81E6B2);
            onTertiary              = sysColor(ctx, android.R.color.system_accent3_800, 0xFF063822);
            tertiaryContainer       = sysColor(ctx, android.R.color.system_accent3_700, 0xFF165136);
            onTertiaryContainer     = sysColor(ctx, android.R.color.system_accent3_100, 0xFFC4FAD9);

            error                   = 0xFFFFB4AB;
            errorContainer          = 0xFF690005;
            onErrorContainer        = 0xFFFFDAD6;
        } else {
            surface                 = sysColor(ctx, android.R.color.system_neutral1_10, 0xFFF8F9FC);
            surfaceContainerLow     = sysColor(ctx, android.R.color.system_neutral1_50, 0xFFF1F3F9);
            surfaceContainer        = blend(surface, sysColor(ctx, android.R.color.system_accent1_100, 0xFFD3E3FD), 0.16f);
            surfaceContainerHigh    = blend(surface, sysColor(ctx, android.R.color.system_accent1_100, 0xFFD3E3FD), 0.28f);
            surfaceContainerHighest = sysColor(ctx, android.R.color.system_neutral2_100, 0xFFE1E5EF);
            onSurface               = sysColor(ctx, android.R.color.system_neutral1_900, 0xFF191C22);
            onSurfaceVariant        = sysColor(ctx, android.R.color.system_neutral2_700, 0xFF454C59);
            outlineVariant          = sysColor(ctx, android.R.color.system_neutral2_200, 0xFFC6CDD9);

            primary                 = sysColor(ctx, android.R.color.system_accent1_600, 0xFF2563EB);
            onPrimary               = 0xFFFFFFFF;
            primaryContainer        = sysColor(ctx, android.R.color.system_accent1_100, 0xFFD8E5FF);
            onPrimaryContainer      = sysColor(ctx, android.R.color.system_accent1_900, 0xFF0A2463);

            secondaryContainer      = sysColor(ctx, android.R.color.system_accent2_100, 0xFFDCE4F4);
            onSecondaryContainer    = sysColor(ctx, android.R.color.system_accent2_900, 0xFF13223A);

            tertiary                = sysColor(ctx, android.R.color.system_accent3_600, 0xFF16794B);
            onTertiary              = 0xFFFFFFFF;
            tertiaryContainer       = sysColor(ctx, android.R.color.system_accent3_100, 0xFFC5F8DA);
            onTertiaryContainer     = sysColor(ctx, android.R.color.system_accent3_900, 0xFF04301B);

            error                   = 0xFFBA1A1A;
            errorContainer          = 0xFFFFDAD6;
            onErrorContainer        = 0xFF410002;
        }
    }

    private static int sysColor(Context ctx, int resId, int fallback) {
        try {
            return ctx.getColor(resId);
        } catch (Exception ignored) {
            return fallback;
        }
    }

    public static int blend(int c1, int c2, float ratio) {
        float inv = 1f - ratio;
        int a = Math.round(Color.alpha(c1) * inv + Color.alpha(c2) * ratio);
        int r = Math.round(Color.red(c1) * inv + Color.red(c2) * ratio);
        int g = Math.round(Color.green(c1) * inv + Color.green(c2) * ratio);
        int b = Math.round(Color.blue(c1) * inv + Color.blue(c2) * ratio);
        return Color.argb(a, r, g, b);
    }

    public static int withAlpha(int color, int alpha) {
        return (color & 0x00FFFFFF) | ((alpha & 0xFF) << 24);
    }

    public static int dp(Context ctx, float v) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, v, ctx.getResources().getDisplayMetrics()));
    }

    public static GradientDrawable roundedRect(int fillColor, float radiusPx) {
        GradientDrawable gd = new GradientDrawable();
        gd.setShape(GradientDrawable.RECTANGLE);
        gd.setColor(fillColor);
        gd.setCornerRadius(radiusPx);
        return gd;
    }

    public static Drawable rippleShape(int fillColor, int rippleColor, float radiusPx) {
        GradientDrawable content = roundedRect(fillColor, radiusPx);
        GradientDrawable mask = roundedRect(0xFFFFFFFF, radiusPx);
        return new RippleDrawable(ColorStateList.valueOf(withAlpha(rippleColor, 46)), content, mask);
    }

    public static Drawable connectedSegment(
            Context ctx, int fillColor, int rippleColor, boolean isLeft, boolean selected) {
        float outer = dp(ctx, 26);
        float inner = selected ? dp(ctx, 26) : dp(ctx, 8);
        float[] radii = isLeft
                ? new float[]{outer, outer, inner, inner, inner, inner, outer, outer}
                : new float[]{inner, inner, outer, outer, outer, outer, inner, inner};

        GradientDrawable content = new GradientDrawable();
        content.setShape(GradientDrawable.RECTANGLE);
        content.setColor(fillColor);
        content.setCornerRadii(radii);

        GradientDrawable mask = new GradientDrawable();
        mask.setShape(GradientDrawable.RECTANGLE);
        mask.setColor(0xFFFFFFFF);
        mask.setCornerRadii(radii);

        return new RippleDrawable(ColorStateList.valueOf(withAlpha(rippleColor, 46)), content, mask);
    }
}
