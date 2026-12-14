package org.gbos.x13s.updater;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Intent;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {
    private static final int REQ_PICK_QUARTZ = 1001;
    private static final String NOTIF_CHANNEL_ID = "image_updater_ready";
    private static final int NOTIF_READY_ID = 7001;

    private final ExecutorService bg = Executors.newCachedThreadPool();
    private final Handler ui = new Handler(Looper.getMainLooper());

    private ExpressiveTheme theme;

    // Top bar
    private TextView chipCurrentVer;
    private TextView btnRefresh;

    // Hero
    private ExpressiveHeroView heroBadge;
    private TextView tvHeadline;
    private TextView chipRelease;

    // Compact error / daemon banner
    private TextView tvBanner;

    // Main controls container
    private TextView tvQuartzSub;
    private TextView btnPickQuartz;
    private TextView segFull;
    private TextView segFast;

    // Progress + collapsible log drawer
    private LinearLayout progressBlock;
    private WavyProgressView wavyProgress;
    private TextView tvStageShort;
    private TextView btnToggleLog;
    private ScrollView logDrawer;
    private TextView tvLogConsole;

    // Primary expressive CTA + secondary text action
    private TextView btnPrimaryCta;
    private TextView btnSecondaryAction;

    // State
    private final List<GitHubReleasesClient.ReleaseInfo> releases = new ArrayList<>();
    private GitHubReleasesClient.ReleaseInfo selectedRelease = null;
    private Map<String, String> lastStatus = null;
    private boolean fullMode = true;
    private boolean logExpanded = false;
    private long logOffset = 0L;
    private boolean importingQuartz = false;
    private boolean notifiedReady = false;
    private boolean activePoll = false;
    private boolean fetchingReleases = false;

    private final Runnable pollTask = new Runnable() {
        @Override
        public void run() {
            if (!activePoll) return;
            refreshStatusAndLogs();
            ui.postDelayed(this, 750);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        theme = new ExpressiveTheme(this);
        ensureNotificationChannel();
        buildUi();
        refreshStatusAndLogs();
        fetchGitHubReleases();
    }

    @Override
    protected void onResume() {
        super.onResume();
        activePoll = true;
        ui.removeCallbacks(pollTask);
        ui.post(pollTask);
    }

    @Override
    protected void onPause() {
        super.onPause();
        activePoll = false;
        ui.removeCallbacks(pollTask);
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        bg.shutdownNow();
    }

    private int dp(float v) {
        return ExpressiveTheme.dp(this, v);
    }

    private void buildUi() {
        getWindow().setStatusBarColor(theme.surface);
        getWindow().setNavigationBarColor(theme.surface);

        ScrollView rootScroll = new ScrollView(this);
        rootScroll.setFillViewport(true);
        rootScroll.setBackgroundColor(theme.surface);

        LinearLayout outer = new LinearLayout(this);
        outer.setOrientation(LinearLayout.VERTICAL);
        outer.setGravity(Gravity.CENTER_HORIZONTAL);
        outer.setPadding(dp(24), dp(20), dp(24), dp(28));
        rootScroll.addView(outer, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        int maxColW = dp(520);
        int screenW = getResources().getDisplayMetrics().widthPixels;
        int colW = (screenW < maxColW + dp(48)) ? ViewGroup.LayoutParams.MATCH_PARENT : maxColW;

        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setGravity(Gravity.CENTER_HORIZONTAL);
        outer.addView(col, new LinearLayout.LayoutParams(colW, ViewGroup.LayoutParams.WRAP_CONTENT));

        // ------------------------------------------------------------------
        // 1. Minimal Top Bar
        // ------------------------------------------------------------------
        LinearLayout topBar = new LinearLayout(this);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams topLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        topLp.bottomMargin = dp(20);
        col.addView(topBar, topLp);

        TextView tvAppTitle = new TextView(this);
        tvAppTitle.setText("Image Updater");
        tvAppTitle.setTextColor(theme.onSurface);
        tvAppTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 18);
        tvAppTitle.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        topBar.addView(tvAppTitle, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        chipCurrentVer = makeChip("...", theme.surfaceContainerHigh, theme.onSurfaceVariant);
        chipCurrentVer.setOnClickListener(v -> showSystemInfoDialog());
        LinearLayout.LayoutParams cvLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        cvLp.rightMargin = dp(8);
        topBar.addView(chipCurrentVer, cvLp);

        btnRefresh = makeIconPill("\u21BB", "Check for updates");
        btnRefresh.setOnClickListener(v -> fetchGitHubReleases());
        LinearLayout.LayoutParams refLp = new LinearLayout.LayoutParams(dp(40), dp(40));
        refLp.rightMargin = dp(6);
        topBar.addView(btnRefresh, refLp);

        TextView btnInfo = makeIconPill("i", "System info and licenses");
        btnInfo.setOnClickListener(v -> showSystemInfoDialog());
        topBar.addView(btnInfo, new LinearLayout.LayoutParams(dp(40), dp(40)));

        // ------------------------------------------------------------------
        // 2. Expressive Hero Section
        // ------------------------------------------------------------------
        heroBadge = new ExpressiveHeroView(this, theme);
        LinearLayout.LayoutParams heroLp = new LinearLayout.LayoutParams(dp(116), dp(116));
        heroLp.topMargin = dp(8);
        heroLp.bottomMargin = dp(18);
        col.addView(heroBadge, heroLp);

        tvHeadline = new TextView(this);
        tvHeadline.setText("Checking...");
        tvHeadline.setTextColor(theme.onSurface);
        tvHeadline.setTextSize(TypedValue.COMPLEX_UNIT_SP, 28);
        tvHeadline.setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD));
        tvHeadline.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams hlLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        hlLp.bottomMargin = dp(10);
        col.addView(tvHeadline, hlLp);

        chipRelease = makeChip("Checking GitHub...", theme.secondaryContainer, theme.onSecondaryContainer);
        chipRelease.setOnClickListener(v -> showReleasePickerDialog());
        LinearLayout.LayoutParams crLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        crLp.bottomMargin = dp(24);
        col.addView(chipRelease, crLp);

        // Compact alert banner (only visible on daemon disconnect / error)
        tvBanner = new TextView(this);
        tvBanner.setBackground(ExpressiveTheme.roundedRect(theme.errorContainer, dp(18)));
        tvBanner.setTextColor(theme.onErrorContainer);
        tvBanner.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        tvBanner.setPadding(dp(16), dp(10), dp(16), dp(10));
        tvBanner.setGravity(Gravity.CENTER);
        tvBanner.setVisibility(View.GONE);
        LinearLayout.LayoutParams banLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        banLp.bottomMargin = dp(16);
        col.addView(tvBanner, banLp);

        // ------------------------------------------------------------------
        // 3. Streamlined Expressive Container (28dp radius)
        // ------------------------------------------------------------------
        LinearLayout panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setBackground(ExpressiveTheme.roundedRect(theme.surfaceContainer, dp(28)));
        panel.setPadding(dp(18), dp(18), dp(18), dp(18));
        LinearLayout.LayoutParams panelLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        panelLp.bottomMargin = dp(22);
        col.addView(panel, panelLp);

        // Row A: Quartz recovery picker
        LinearLayout quartzRow = new LinearLayout(this);
        quartzRow.setOrientation(LinearLayout.HORIZONTAL);
        quartzRow.setGravity(Gravity.CENTER_VERTICAL);
        quartzRow.setBackground(ExpressiveTheme.roundedRect(theme.surfaceContainerHigh, dp(20)));
        quartzRow.setPadding(dp(16), dp(14), dp(12), dp(14));
        LinearLayout.LayoutParams qrLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        qrLp.bottomMargin = dp(12);
        panel.addView(quartzRow, qrLp);

        LinearLayout qTextCol = new LinearLayout(this);
        qTextCol.setOrientation(LinearLayout.VERTICAL);
        quartzRow.addView(qTextCol, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView tvQuartzLabel = new TextView(this);
        tvQuartzLabel.setText("Quartz image");
        tvQuartzLabel.setTextColor(theme.onSurface);
        tvQuartzLabel.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        tvQuartzLabel.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        qTextCol.addView(tvQuartzLabel);

        tvQuartzSub = new TextView(this);
        tvQuartzSub.setText("Not selected");
        tvQuartzSub.setTextColor(theme.onSurfaceVariant);
        tvQuartzSub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        qTextCol.addView(tvQuartzSub);

        btnPickQuartz = makeTonalPill("Choose");
        btnPickQuartz.setOnClickListener(v -> launchQuartzPicker());
        quartzRow.addView(btnPickQuartz, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(40)));

        // Row B: Material 3 Expressive Connected Pill Group (Full | Fast)
        LinearLayout segRow = new LinearLayout(this);
        segRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams segLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(48));
        panel.addView(segRow, segLp);

        segFull = new TextView(this);
        segFull.setGravity(Gravity.CENTER);
        segFull.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        segFull.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        segFull.setOnClickListener(v -> {
            fullMode = true;
            updateSegmentedToggle();
        });
        LinearLayout.LayoutParams sfLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f);
        sfLp.rightMargin = dp(3);
        segRow.addView(segFull, sfLp);

        segFast = new TextView(this);
        segFast.setGravity(Gravity.CENTER);
        segFast.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        segFast.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        segFast.setOnClickListener(v -> {
            fullMode = false;
            updateSegmentedToggle();
        });
        LinearLayout.LayoutParams sfastLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f);
        sfastLp.leftMargin = dp(3);
        segRow.addView(segFast, sfastLp);
        updateSegmentedToggle();

        // Row C: Expressive Wavy Progress + Collapsible Log Drawer (hidden when idle)
        progressBlock = new LinearLayout(this);
        progressBlock.setOrientation(LinearLayout.VERTICAL);
        progressBlock.setVisibility(View.GONE);
        LinearLayout.LayoutParams pbBlkLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        pbBlkLp.topMargin = dp(16);
        panel.addView(progressBlock, pbBlkLp);

        wavyProgress = new WavyProgressView(this, theme);
        LinearLayout.LayoutParams wpLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(22));
        wpLp.bottomMargin = dp(8);
        progressBlock.addView(wavyProgress, wpLp);

        LinearLayout stageRow = new LinearLayout(this);
        stageRow.setOrientation(LinearLayout.HORIZONTAL);
        stageRow.setGravity(Gravity.CENTER_VERTICAL);
        progressBlock.addView(stageRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        tvStageShort = new TextView(this);
        tvStageShort.setTextColor(theme.onSurfaceVariant);
        tvStageShort.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        stageRow.addView(tvStageShort, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        btnToggleLog = makeChip("Log", theme.surfaceContainerHigh, theme.onSurfaceVariant);
        btnToggleLog.setOnClickListener(v -> {
            logExpanded = !logExpanded;
            logDrawer.setVisibility(logExpanded ? View.VISIBLE : View.GONE);
            btnToggleLog.setText(logExpanded ? "Hide log" : "Log");
        });
        stageRow.addView(btnToggleLog, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        logDrawer = new ScrollView(this);
        logDrawer.setBackground(ExpressiveTheme.roundedRect(theme.surfaceContainerLow, dp(16)));
        logDrawer.setPadding(dp(12), dp(10), dp(12), dp(10));
        logDrawer.setVisibility(View.GONE);
        LinearLayout.LayoutParams ldLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(180));
        ldLp.topMargin = dp(10);
        progressBlock.addView(logDrawer, ldLp);

        tvLogConsole = new TextView(this);
        tvLogConsole.setTextColor(theme.onSurfaceVariant);
        tvLogConsole.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f);
        tvLogConsole.setTypeface(Typeface.MONOSPACE);
        logDrawer.addView(tvLogConsole, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // ------------------------------------------------------------------
        // 4. Primary Expressive Pill CTA
        // ------------------------------------------------------------------
        btnPrimaryCta = new TextView(this);
        btnPrimaryCta.setGravity(Gravity.CENTER);
        btnPrimaryCta.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        btnPrimaryCta.setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD));
        btnPrimaryCta.setPadding(dp(32), 0, dp(32), 0);
        btnPrimaryCta.setMinimumWidth(dp(220));
        btnPrimaryCta.setOnClickListener(v -> onPrimaryCtaClicked());
        LinearLayout.LayoutParams ctaLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(56));
        col.addView(btnPrimaryCta, ctaLp);

        btnSecondaryAction = new TextView(this);
        btnSecondaryAction.setGravity(Gravity.CENTER);
        btnSecondaryAction.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f);
        btnSecondaryAction.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        btnSecondaryAction.setTextColor(theme.onSurfaceVariant);
        btnSecondaryAction.setPadding(dp(16), dp(12), dp(16), dp(8));
        btnSecondaryAction.setVisibility(View.GONE);
        btnSecondaryAction.setOnClickListener(v -> discardStagedUpdate());
        col.addView(btnSecondaryAction, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        setContentView(rootScroll);
        updatePrimaryCta();
    }

    private TextView makeChip(String text, int bg, int fg) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(fg);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        tv.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        tv.setPadding(dp(14), dp(7), dp(14), dp(7));
        tv.setBackground(ExpressiveTheme.rippleShape(bg, fg, dp(999)));
        return tv;
    }

    private TextView makeTonalPill(String text) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setGravity(Gravity.CENTER);
        tv.setTextColor(theme.onSecondaryContainer);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f);
        tv.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        tv.setPadding(dp(18), 0, dp(18), 0);
        tv.setBackground(ExpressiveTheme.rippleShape(theme.secondaryContainer, theme.onSecondaryContainer, dp(999)));
        return tv;
    }

    private TextView makeIconPill(String symbol, String desc) {
        TextView tv = new TextView(this);
        tv.setText(symbol);
        tv.setContentDescription(desc);
        tv.setGravity(Gravity.CENTER);
        tv.setTextColor(theme.onSurfaceVariant);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        tv.setTypeface(Typeface.create("sans-serif-medium", Typeface.BOLD));
        tv.setBackground(ExpressiveTheme.rippleShape(theme.surfaceContainerHigh, theme.onSurface, dp(999)));
        return tv;
    }

    private void updateSegmentedToggle() {
        segFull.setText(fullMode ? "\u2713  Full" : "Full");
        segFast.setText(!fullMode ? "\u2713  Fast" : "Fast");

        segFull.setTextColor(fullMode ? theme.onSecondaryContainer : theme.onSurfaceVariant);
        segFast.setTextColor(!fullMode ? theme.onSecondaryContainer : theme.onSurfaceVariant);

        segFull.setBackground(ExpressiveTheme.connectedSegment(
                this,
                fullMode ? theme.secondaryContainer : theme.surfaceContainerHigh,
                theme.onSurface,
                true,
                fullMode));
        segFast.setBackground(ExpressiveTheme.connectedSegment(
                this,
                !fullMode ? theme.secondaryContainer : theme.surfaceContainerHigh,
                theme.onSurface,
                false,
                !fullMode));
    }

    private void fetchGitHubReleases() {
        if (fetchingReleases) return;
        fetchingReleases = true;
        btnRefresh.setAlpha(0.5f);
        chipRelease.setText("Checking GitHub...");

        bg.execute(() -> {
            try {
                List<GitHubReleasesClient.ReleaseInfo> list =
                        GitHubReleasesClient.fetchReleases(GitHubReleasesClient.DEFAULT_REPO);
                ui.post(() -> {
                    fetchingReleases = false;
                    btnRefresh.setAlpha(1f);
                    releases.clear();
                    releases.addAll(list);
                    selectedRelease = releases.isEmpty() ? null : releases.get(0);
                    renderState();
                });
            } catch (Exception e) {
                ui.post(() -> {
                    fetchingReleases = false;
                    btnRefresh.setAlpha(1f);
                    chipRelease.setText("Offline \u2022 Retry");
                    renderState();
                });
            }
        });
    }

    private void refreshStatusAndLogs() {
        bg.execute(() -> {
            try {
                Map<String, String> st = DaemonClient.getStatus();
                DaemonClient.LogChunk chunk = null;
                String state = st.getOrDefault("STATE", "IDLE");
                if ("RUNNING".equals(state) || "ERROR".equals(state) || "STAGED".equals(state)) {
                    chunk = DaemonClient.getLogs(logOffset);
                }
                final DaemonClient.LogChunk finalChunk = chunk;
                ui.post(() -> {
                    lastStatus = st;
                    tvBanner.setVisibility(View.GONE);
                    if (finalChunk != null && finalChunk.text != null && !finalChunk.text.isEmpty()) {
                        if (logOffset == 0L) tvLogConsole.setText(finalChunk.text);
                        else tvLogConsole.append(finalChunk.text);
                        logOffset = finalChunk.nextOffset;
                        if (logExpanded) {
                            logDrawer.post(() -> logDrawer.fullScroll(View.FOCUS_DOWN));
                        }
                    }
                    renderState();
                });
            } catch (Exception e) {
                ui.post(() -> {
                    tvBanner.setVisibility(View.VISIBLE);
                    tvBanner.setText("Updater service unavailable");
                    heroBadge.setMode(ExpressiveHeroView.MODE_ERROR);
                    renderState();
                });
            }
        });
    }

    private void renderState() {
        boolean daemonOk = lastStatus != null;
        String state = daemonOk ? lastStatus.getOrDefault("STATE", "IDLE") : "IDLE";
        boolean isRunning = "RUNNING".equals(state);
        boolean isStaged = daemonOk && ("STAGED".equals(state) || "1".equals(lastStatus.getOrDefault("PENDING_UPDATE", "0")));
        boolean isError = "ERROR".equals(state);
        boolean hasQuartz = daemonOk && "1".equals(lastStatus.getOrDefault("CACHED_QUARTZ", "0"));

        // Installed version pill
        if (daemonOk) {
            String curTag = lastStatus.getOrDefault("CUR_GBOS_RELEASE_TAG", "dev");
            String curKver = lastStatus.getOrDefault("CUR_KERNEL_VER", "");
            chipCurrentVer.setText(curKver.isEmpty() ? curTag : (curTag + " \u2022 " + curKver));
        }

        // Release chip
        if (selectedRelease != null) {
            StringBuilder sb = new StringBuilder(selectedRelease.tag);
            if (!selectedRelease.gitShortSha.isEmpty()) {
                sb.append(" \u2022 ").append(selectedRelease.gitShortSha.substring(0, Math.min(7, selectedRelease.gitShortSha.length())));
            }
            if (releases.size() > 1) sb.append(" \u25BE");
            chipRelease.setText(sb.toString());
        } else if (!fetchingReleases) {
            chipRelease.setText("No releases found");
        }

        // Quartz status
        if (importingQuartz) {
            tvQuartzSub.setText("Importing...");
            btnPickQuartz.setText("...");
        } else if (hasQuartz) {
            long qBytes = 0;
            try {
                qBytes = Long.parseLong(lastStatus.getOrDefault("CACHED_QUARTZ_BYTES", "0"));
            } catch (NumberFormatException ignored) {
            }
            tvQuartzSub.setText(String.format(Locale.US, "%.1f GB cached", qBytes / (1024.0 * 1024.0 * 1024.0)));
            btnPickQuartz.setText("Replace");
        } else {
            tvQuartzSub.setText("Required \u2022 local only");
            btnPickQuartz.setText("Choose");
        }

        // Hero & Progress state
        if (importingQuartz) {
            heroBadge.setMode(ExpressiveHeroView.MODE_BUILDING);
            tvHeadline.setText("Importing image");
            progressBlock.setVisibility(View.VISIBLE);
            wavyProgress.setIndeterminate(true);
            tvStageShort.setText("Copying recovery.zip...");
        } else if (isRunning) {
            int pct = 0;
            try {
                pct = Integer.parseInt(lastStatus.getOrDefault("PROGRESS", "0"));
            } catch (NumberFormatException ignored) {
            }
            heroBadge.setMode(ExpressiveHeroView.MODE_BUILDING);
            tvHeadline.setText("Building update");
            progressBlock.setVisibility(View.VISIBLE);
            wavyProgress.setProgress(pct);
            tvStageShort.setText(pct + "% \u2022 " + shortStage(lastStatus.getOrDefault("STAGE_MSG", "Working...")));
        } else if (isStaged) {
            heroBadge.setMode(ExpressiveHeroView.MODE_READY);
            tvHeadline.setText("Ready to restart");
            progressBlock.setVisibility(View.GONE);
            if (!notifiedReady) {
                notifiedReady = true;
                postUpdateReadyNotification(lastStatus.getOrDefault("STAGED_RELEASE_TAG", "update"));
            }
        } else if (isError) {
            heroBadge.setMode(ExpressiveHeroView.MODE_ERROR);
            tvHeadline.setText("Update failed");
            progressBlock.setVisibility(View.VISIBLE);
            wavyProgress.setProgress(0);
            tvStageShort.setText(shortStage(lastStatus.getOrDefault("ERROR_MSG", "Check log")));
        } else {
            heroBadge.setMode(ExpressiveHeroView.MODE_AVAILABLE);
            progressBlock.setVisibility(View.GONE);
            if (selectedRelease != null && daemonOk) {
                String curSha = lastStatus.getOrDefault("CUR_GBOS_GIT_SHA", "");
                boolean same = !curSha.isEmpty() && !selectedRelease.gitShortSha.isEmpty()
                        && curSha.startsWith(selectedRelease.gitShortSha);
                tvHeadline.setText(same ? "Up to date" : "Update available");
            } else if (selectedRelease != null) {
                tvHeadline.setText("Update available");
            } else if (!fetchingReleases) {
                tvHeadline.setText("No update found");
            }
        }

        // Enable / disable controls cleanly
        boolean busy = isRunning || importingQuartz;
        btnPickQuartz.setEnabled(daemonOk && !busy);
        btnPickQuartz.setAlpha((daemonOk && !busy) ? 1f : 0.45f);
        segFull.setEnabled(!busy);
        segFast.setEnabled(!busy);
        segFull.setAlpha(busy ? 0.5f : 1f);
        segFast.setAlpha(busy ? 0.5f : 1f);

        updatePrimaryCta();
    }

    private String shortStage(String raw) {
        if (raw == null || raw.isEmpty()) return "Working...";
        return raw.length() > 44 ? raw.substring(0, 41) + "..." : raw;
    }

    private void updatePrimaryCta() {
        boolean daemonOk = lastStatus != null;
        String state = daemonOk ? lastStatus.getOrDefault("STATE", "IDLE") : "IDLE";
        boolean isRunning = "RUNNING".equals(state);
        boolean isStaged = daemonOk && ("STAGED".equals(state) || "1".equals(lastStatus.getOrDefault("PENDING_UPDATE", "0")));
        boolean hasQuartz = daemonOk && "1".equals(lastStatus.getOrDefault("CACHED_QUARTZ", "0"));

        if (isStaged && !isRunning) {
            btnPrimaryCta.setText("Restart & install");
            btnPrimaryCta.setTextColor(theme.onTertiary);
            btnPrimaryCta.setBackground(ExpressiveTheme.rippleShape(theme.tertiary, theme.onTertiary, dp(999)));
            btnPrimaryCta.setEnabled(true);
            btnPrimaryCta.setAlpha(1f);
            btnSecondaryAction.setText("Discard staged update");
            btnSecondaryAction.setVisibility(View.VISIBLE);
        } else if (isRunning) {
            btnPrimaryCta.setText("Cancel");
            btnPrimaryCta.setTextColor(theme.onSecondaryContainer);
            btnPrimaryCta.setBackground(ExpressiveTheme.rippleShape(theme.secondaryContainer, theme.onSecondaryContainer, dp(999)));
            btnPrimaryCta.setEnabled(true);
            btnPrimaryCta.setAlpha(1f);
            btnSecondaryAction.setVisibility(View.GONE);
        } else if (!hasQuartz && daemonOk && !importingQuartz) {
            btnPrimaryCta.setText("Choose quartz image");
            btnPrimaryCta.setTextColor(theme.onPrimary);
            btnPrimaryCta.setBackground(ExpressiveTheme.rippleShape(theme.primary, theme.onPrimary, dp(999)));
            btnPrimaryCta.setEnabled(true);
            btnPrimaryCta.setAlpha(1f);
            btnSecondaryAction.setVisibility(View.GONE);
        } else {
            boolean ready = daemonOk && !importingQuartz && hasQuartz && selectedRelease != null;
            btnPrimaryCta.setText("Update");
            btnPrimaryCta.setTextColor(theme.onPrimary);
            btnPrimaryCta.setBackground(ExpressiveTheme.rippleShape(theme.primary, theme.onPrimary, dp(999)));
            btnPrimaryCta.setEnabled(ready);
            btnPrimaryCta.setAlpha(ready ? 1f : 0.42f);
            btnSecondaryAction.setVisibility(View.GONE);
        }
    }

    private void onPrimaryCtaClicked() {
        if (lastStatus == null) return;
        String state = lastStatus.getOrDefault("STATE", "IDLE");
        boolean isRunning = "RUNNING".equals(state);
        boolean isStaged = "STAGED".equals(state) || "1".equals(lastStatus.getOrDefault("PENDING_UPDATE", "0"));
        boolean hasQuartz = "1".equals(lastStatus.getOrDefault("CACHED_QUARTZ", "0"));

        if (isStaged && !isRunning) {
            confirmAndReboot();
        } else if (isRunning) {
            cancelUpdateFlow();
        } else if (!hasQuartz) {
            launchQuartzPicker();
        } else {
            startUpdateFlow();
        }
    }

    private void showReleasePickerDialog() {
        if (releases.isEmpty()) {
            fetchGitHubReleases();
            return;
        }
        String[] labels = new String[releases.size()];
        int checked = 0;
        for (int i = 0; i < releases.size(); i++) {
            GitHubReleasesClient.ReleaseInfo r = releases.get(i);
            labels[i] = r.toString();
            if (r == selectedRelease) checked = i;
        }
        new AlertDialog.Builder(this)
                .setTitle("Select release")
                .setSingleChoiceItems(labels, checked, (d, which) -> {
                    selectedRelease = releases.get(which);
                    renderState();
                    d.dismiss();
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void launchQuartzPicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        intent.putExtra(Intent.EXTRA_MIME_TYPES, new String[]{"application/zip", "application/octet-stream"});
        startActivityForResult(intent, REQ_PICK_QUARTZ);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_PICK_QUARTZ && resultCode == RESULT_OK && data != null && data.getData() != null) {
            importPickedQuartzUri(data.getData());
        }
    }

    private void importPickedQuartzUri(Uri uri) {
        importingQuartz = true;
        renderState();

        bg.execute(() -> {
            File tmp = new File(getFilesDir(), "quartz-import.zip");
            try {
                try (InputStream is = getContentResolver().openInputStream(uri);
                     FileOutputStream fos = new FileOutputStream(tmp)) {
                    if (is == null) throw new Exception("Cannot open file");
                    byte[] buf = new byte[1024 * 1024];
                    int n;
                    while ((n = is.read(buf)) > 0) {
                        fos.write(buf, 0, n);
                    }
                    fos.getFD().sync();
                }
                DaemonClient.importQuartz(tmp.getAbsolutePath());
                ui.post(() -> {
                    importingQuartz = false;
                    Toast.makeText(this, "Quartz image ready", Toast.LENGTH_SHORT).show();
                    refreshStatusAndLogs();
                });
            } catch (Exception e) {
                tmp.delete();
                ui.post(() -> {
                    importingQuartz = false;
                    Toast.makeText(this, "Import failed: " + e.getMessage(), Toast.LENGTH_LONG).show();
                    renderState();
                });
            }
        });
    }

    private void startUpdateFlow() {
        if (selectedRelease == null || lastStatus == null) return;
        final GitHubReleasesClient.ReleaseInfo rel = selectedRelease;
        final String mode = fullMode ? "full" : "fast";
        final boolean needRootfs = !"1".equals(lastStatus.get("HAS_ROOTFS"));

        logOffset = 0L;
        notifiedReady = false;
        tvLogConsole.setText("");
        heroBadge.setMode(ExpressiveHeroView.MODE_BUILDING);
        tvHeadline.setText("Building update");
        progressBlock.setVisibility(View.VISIBLE);
        wavyProgress.setIndeterminate(true);
        tvStageShort.setText(needRootfs ? "Preparing build tools..." : "Starting...");
        btnPrimaryCta.setEnabled(false);

        bg.execute(() -> {
            try {
                if (needRootfs) {
                    File rootfsTar = GitHubReleasesClient.downloadVerifiedAlpineMinirootfs(getFilesDir());
                    DaemonClient.importRootfs(rootfsTar.getAbsolutePath());
                }
                DaemonClient.startUpdate(mode, rel.tag, rel.bundleUrl, rel.bundleSha256, rel.repoTarballUrl);
                ui.post(this::refreshStatusAndLogs);
            } catch (Exception e) {
                ui.post(() -> {
                    heroBadge.setMode(ExpressiveHeroView.MODE_ERROR);
                    tvHeadline.setText("Update failed");
                    tvStageShort.setText(shortStage(e.getMessage()));
                    updatePrimaryCta();
                });
            }
        });
    }

    private void cancelUpdateFlow() {
        bg.execute(() -> {
            try {
                DaemonClient.cancelUpdate();
                ui.post(this::refreshStatusAndLogs);
            } catch (Exception e) {
                ui.post(() -> Toast.makeText(this, e.getMessage(), Toast.LENGTH_SHORT).show());
            }
        });
    }

    private void discardStagedUpdate() {
        bg.execute(() -> {
            try {
                DaemonClient.clearStaged();
                notifiedReady = false;
                ui.post(this::refreshStatusAndLogs);
            } catch (Exception e) {
                ui.post(() -> Toast.makeText(this, e.getMessage(), Toast.LENGTH_SHORT).show());
            }
        });
    }

    private void confirmAndReboot() {
        new AlertDialog.Builder(this)
                .setTitle("Restart and install?")
                .setMessage("Your device will restart to apply the staged image. Apps and data are preserved.")
                .setPositiveButton("Restart", (d, w) -> bg.execute(() -> {
                    try {
                        DaemonClient.rebootAndInstall();
                    } catch (Exception e) {
                        ui.post(() -> Toast.makeText(this, "Restart failed: " + e.getMessage(), Toast.LENGTH_LONG).show());
                    }
                }))
                .setNegativeButton("Later", null)
                .show();
    }

    private void showSystemInfoDialog() {
        bg.execute(() -> {
            StringBuilder sb = new StringBuilder();
            if (lastStatus != null) {
                sb.append("Installed: ").append(lastStatus.getOrDefault("CUR_GBOS_RELEASE_TAG", "dev"))
                  .append(" (").append(lastStatus.getOrDefault("CUR_GBOS_GIT_SHA", "unknown")).append(")\n");
                sb.append("Kernel: ").append(lastStatus.getOrDefault("CUR_KERNEL_VER", "unknown")).append("\n");
                sb.append("Built: ").append(lastStatus.getOrDefault("CUR_BUILD_DATE", "unknown")).append("\n");
                sb.append("EL2/KVM: ").append("1".equals(lastStatus.getOrDefault("CUR_EL2_ENABLED", "0")) ? "Enabled" : "EL1");
                if ("1".equals(lastStatus.getOrDefault("HAS_TCBLAUNCH", "0"))) sb.append(" (tcblaunch preserved)");
                sb.append("\nFree storage: ").append(lastStatus.getOrDefault("DATA_FREE_MIB", "?")).append(" MiB\n");
                String lastRes = lastStatus.getOrDefault("LAST_STATUS", "");
                if (!lastRes.isEmpty()) {
                    sb.append("Last update: ").append(lastRes).append("\n");
                }
                sb.append("\n");
            }
            try {
                sb.append(DaemonClient.getLicenses());
            } catch (Exception e) {
                sb.append("Open-Source Licenses:\n")
                  .append("• Linux Kernel: GPL-2.0-only (patched source on GitHub Releases)\n")
                  .append("• Mesa Turnip & libdrm: MIT License\n")
                  .append("• Source: github.com/Inderix/googlebook-x13s\n");
            }
            final String msg = sb.toString();
            ui.post(() -> new AlertDialog.Builder(this)
                    .setTitle("System Info & Licenses")
                    .setMessage(msg)
                    .setPositiveButton("Close", null)
                    .show());
        });
    }

    private void ensureNotificationChannel() {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) {
            NotificationChannel ch = new NotificationChannel(
                    NOTIF_CHANNEL_ID, "Image Updates", NotificationManager.IMPORTANCE_HIGH);
            ch.setDescription("Notifies when an image update is ready to install.");
            nm.createNotificationChannel(ch);
        }
    }

    private void postUpdateReadyNotification(String releaseTag) {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm == null) return;
        Intent i = new Intent(this, MainActivity.class);
        PendingIntent pi = PendingIntent.getActivity(
                this, 0, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Notification n = new Notification.Builder(this, NOTIF_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher)
                .setContentTitle("Image update ready")
                .setContentText("Restart to finish installing " + releaseTag + ".")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build();
        nm.notify(NOTIF_READY_ID, n);
    }
}
