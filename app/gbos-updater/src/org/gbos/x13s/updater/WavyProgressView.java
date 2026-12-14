package org.gbos.x13s.updater;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.view.View;
import android.view.animation.LinearInterpolator;

/**
 * Material 3 Expressive animated wavy linear progress indicator.
 */
public final class WavyProgressView extends View {
    private final Paint activePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint trackPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint stopDotPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path wavePath = new Path();

    private float progress = 0f; // 0..1
    private float displayedProgress = 0f;
    private boolean indeterminate = false;
    private float phase = 0f;
    private ValueAnimator animator;

    public WavyProgressView(Context context, ExpressiveTheme theme) {
        super(context);
        float stroke = ExpressiveTheme.dp(context, 4.5f);
        activePaint.setStyle(Paint.Style.STROKE);
        activePaint.setStrokeWidth(stroke);
        activePaint.setStrokeCap(Paint.Cap.ROUND);
        activePaint.setColor(theme.primary);

        trackPaint.setStyle(Paint.Style.STROKE);
        trackPaint.setStrokeWidth(stroke);
        trackPaint.setStrokeCap(Paint.Cap.ROUND);
        trackPaint.setColor(theme.surfaceContainerHighest);

        stopDotPaint.setStyle(Paint.Style.FILL);
        stopDotPaint.setColor(theme.primary);
    }

    public void setProgress(int pct) {
        this.indeterminate = false;
        this.progress = Math.max(0f, Math.min(1f, pct / 100f));
        ensureAnimating();
        invalidate();
    }

    public void setIndeterminate(boolean indet) {
        this.indeterminate = indet;
        ensureAnimating();
        invalidate();
    }

    private void ensureAnimating() {
        if (animator != null) return;
        animator = ValueAnimator.ofFloat(0f, 1f);
        animator.setDuration(1000L);
        animator.setRepeatCount(ValueAnimator.INFINITE);
        animator.setInterpolator(new LinearInterpolator());
        animator.addUpdateListener(a -> {
            phase += 0.16f;
            if (phase > (float) (Math.PI * 200.0)) phase = 0f;
            displayedProgress += (progress - displayedProgress) * 0.15f;
            invalidate();
        });
        animator.start();
    }

    @Override
    protected void onDetachedFromWindow() {
        super.onDetachedFromWindow();
        if (animator != null) {
            animator.cancel();
            animator = null;
        }
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float w = getWidth();
        float h = getHeight();
        float cy = h * 0.5f;
        float pad = activePaint.getStrokeWidth();
        float availW = Math.max(1f, w - pad * 2f);
        float amp = Math.min(h * 0.28f, ExpressiveTheme.dp(getContext(), 4.2f));
        float waveLen = ExpressiveTheme.dp(getContext(), 28f);
        float gap = ExpressiveTheme.dp(getContext(), 7f);

        float startX = pad;
        float activeEndX;
        if (indeterminate) {
            float cycle = (phase * 0.08f) % 1.4f;
            float segW = availW * 0.38f;
            startX = pad + Math.max(0f, (cycle - 0.38f) * availW);
            activeEndX = Math.min(pad + availW, pad + cycle * availW);
            if (startX > pad + gap) {
                canvas.drawLine(pad, cy, startX - gap, cy, trackPaint);
            }
            if (activeEndX + gap < pad + availW) {
                canvas.drawLine(activeEndX + gap, cy, pad + availW, cy, trackPaint);
            }
            if (activeEndX > startX + 2f) {
                drawWave(canvas, startX, activeEndX, cy, amp, waveLen);
            }
            return;
        }

        float p = Math.max(0.02f, displayedProgress);
        activeEndX = pad + availW * p;
        drawWave(canvas, startX, activeEndX, cy, amp, waveLen);

        float trackStart = activeEndX + gap;
        if (trackStart < pad + availW) {
            canvas.drawLine(trackStart, cy, pad + availW, cy, trackPaint);
            canvas.drawCircle(pad + availW, cy, activePaint.getStrokeWidth() * 0.42f, stopDotPaint);
        }
    }

    private void drawWave(Canvas canvas, float x0, float x1, float cy, float amp, float waveLen) {
        wavePath.reset();
        float step = 3f;
        boolean first = true;
        for (float x = x0; x <= x1; x += step) {
            float y = cy + (float) Math.sin((x / waveLen) * Math.PI * 2.0 - phase) * amp;
            if (first) {
                wavePath.moveTo(x, y);
                first = false;
            } else {
                wavePath.lineTo(x, y);
            }
        }
        float endY = cy + (float) Math.sin((x1 / waveLen) * Math.PI * 2.0 - phase) * amp;
        wavePath.lineTo(x1, endY);
        canvas.drawPath(wavePath, activePaint);
    }
}
