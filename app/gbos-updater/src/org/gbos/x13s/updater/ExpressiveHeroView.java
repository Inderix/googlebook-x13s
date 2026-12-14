package org.gbos.x13s.updater;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.view.View;
import android.view.animation.LinearInterpolator;

/**
 * Material 3 Expressive morphing geometric hero badge:
 * - IDLE / AVAILABLE: 12-scallop "Cookie / Sunny" container with update arrow
 * - BUILDING: smoothly rotating 10-lobe expressive scallop
 * - READY: 4-lobe expressive clover container with crisp checkmark
 * - ERROR: rounded expressive diamond container with alert glyph
 */
public final class ExpressiveHeroView extends View {
    public static final int MODE_AVAILABLE = 0;
    public static final int MODE_BUILDING  = 1;
    public static final int MODE_READY     = 2;
    public static final int MODE_ERROR     = 3;

    private final ExpressiveTheme theme;
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glyphPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path shapePath = new Path();

    private int mode = MODE_AVAILABLE;
    private float angleDeg = 0f;
    private float targetLobes = 12f;
    private float currentLobes = 12f;
    private float targetAmp = 0.068f;
    private float currentAmp = 0.068f;

    private ValueAnimator spinAnim;

    public ExpressiveHeroView(Context context, ExpressiveTheme theme) {
        super(context);
        this.theme = theme;
        fillPaint.setStyle(Paint.Style.FILL);
        glyphPaint.setStyle(Paint.Style.STROKE);
        glyphPaint.setStrokeCap(Paint.Cap.ROUND);
        glyphPaint.setStrokeJoin(Paint.Join.ROUND);
        applyPalette();
        startSpinAnimator();
    }

    public void setMode(int newMode) {
        if (this.mode == newMode) return;
        this.mode = newMode;
        switch (newMode) {
            case MODE_BUILDING:
                targetLobes = 10f;
                targetAmp = 0.088f;
                break;
            case MODE_READY:
                targetLobes = 4f;
                targetAmp = 0.115f;
                break;
            case MODE_ERROR:
                targetLobes = 4f;
                targetAmp = 0.075f;
                break;
            case MODE_AVAILABLE:
            default:
                targetLobes = 12f;
                targetAmp = 0.068f;
                break;
        }
        applyPalette();
        invalidate();
    }

    private void applyPalette() {
        switch (mode) {
            case MODE_READY:
                fillPaint.setColor(theme.tertiaryContainer);
                glyphPaint.setColor(theme.onTertiaryContainer);
                break;
            case MODE_ERROR:
                fillPaint.setColor(theme.errorContainer);
                glyphPaint.setColor(theme.onErrorContainer);
                break;
            case MODE_BUILDING:
                fillPaint.setColor(theme.primaryContainer);
                glyphPaint.setColor(theme.onPrimaryContainer);
                break;
            case MODE_AVAILABLE:
            default:
                fillPaint.setColor(theme.primaryContainer);
                glyphPaint.setColor(theme.onPrimaryContainer);
                break;
        }
    }

    private void startSpinAnimator() {
        if (spinAnim != null) spinAnim.cancel();
        spinAnim = ValueAnimator.ofFloat(0f, 1f);
        spinAnim.setDuration(1000L);
        spinAnim.setRepeatCount(ValueAnimator.INFINITE);
        spinAnim.setInterpolator(new LinearInterpolator());
        spinAnim.addUpdateListener(a -> {
            float speed = (mode == MODE_BUILDING) ? 1.15f : 0.16f;
            angleDeg = (angleDeg + speed) % 360f;
            currentLobes += (targetLobes - currentLobes) * 0.12f;
            currentAmp += (targetAmp - currentAmp) * 0.12f;
            invalidate();
        });
        spinAnim.start();
    }

    @Override
    protected void onDetachedFromWindow() {
        super.onDetachedFromWindow();
        if (spinAnim != null) {
            spinAnim.cancel();
            spinAnim = null;
        }
    }

    @Override
    protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (spinAnim == null) {
            startSpinAnimator();
        }
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float w = getWidth();
        float h = getHeight();
        float cx = w * 0.5f;
        float cy = h * 0.5f;
        float baseR = Math.min(w, h) * 0.42f;

        // Draw M3 Expressive scalloped / clover contour
        shapePath.reset();
        int steps = 160;
        double rotRad = Math.toRadians(mode == MODE_READY ? 45.0 + Math.sin(Math.toRadians(angleDeg * 2.0)) * 4.0 : angleDeg);
        for (int i = 0; i <= steps; i++) {
            double theta = (2.0 * Math.PI * i) / steps;
            double r = baseR * (1.0 + currentAmp * Math.cos(currentLobes * theta));
            float x = cx + (float) (r * Math.cos(theta + rotRad));
            float y = cy + (float) (r * Math.sin(theta + rotRad));
            if (i == 0) shapePath.moveTo(x, y);
            else shapePath.lineTo(x, y);
        }
        shapePath.close();
        canvas.drawPath(shapePath, fillPaint);

        // Draw crisp centered glyph
        float s = baseR * 0.46f;
        glyphPaint.setStrokeWidth(Math.max(4f, baseR * 0.125f));
        if (mode == MODE_READY) {
            // Crisp expressive checkmark
            Path p = new Path();
            p.moveTo(cx - s * 0.72f, cy + s * 0.04f);
            p.lineTo(cx - s * 0.18f, cy + s * 0.58f);
            p.lineTo(cx + s * 0.78f, cy - s * 0.48f);
            canvas.drawPath(p, glyphPaint);
        } else if (mode == MODE_ERROR) {
            // Exclamation mark
            canvas.drawLine(cx, cy - s * 0.65f, cx, cy + s * 0.18f, glyphPaint);
            Paint dot = new Paint(Paint.ANTI_ALIAS_FLAG);
            dot.setStyle(Paint.Style.FILL);
            dot.setColor(glyphPaint.getColor());
            canvas.drawCircle(cx, cy + s * 0.60f, glyphPaint.getStrokeWidth() * 0.55f, dot);
        } else {
            // Bold upward update arrow + base pill bar
            float bob = (mode == MODE_BUILDING)
                    ? (float) Math.sin(Math.toRadians(angleDeg * 6.0)) * (s * 0.14f)
                    : 0f;
            float ay = cy + bob;
            canvas.drawLine(cx, ay + s * 0.40f, cx, ay - s * 0.65f, glyphPaint);
            Path head = new Path();
            head.moveTo(cx - s * 0.55f, ay - s * 0.12f);
            head.lineTo(cx, ay - s * 0.68f);
            head.lineTo(cx + s * 0.55f, ay - s * 0.12f);
            canvas.drawPath(head, glyphPaint);
            canvas.drawLine(cx - s * 0.58f, cy + s * 0.78f, cx + s * 0.58f, cy + s * 0.78f, glyphPaint);
        }
    }
}
