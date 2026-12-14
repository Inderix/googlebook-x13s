package org.gbos.x13s.updater;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.AdapterView;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.Spinner;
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
    private static final String NOTIF_CHANNEL_ID = "gbos_updater_ready";
    private static final int NOTIF_READY_ID = 7001;

    private final ExecutorService bg = Executors.newCachedThreadPool();
    private final Handler ui = new Handler(Looper.getMainLooper());

    // UI references
    private TextView tvInstalledSummary;
    private TextView tvLastResult;
    private TextView tvDaemonWarning;

    private LinearLayout cardReady;
    private TextView tvReadySubtitle;
    private Button btnRebootInstall;
    private Button btnDiscardStaged;

    private Spinner spReleases;
    private TextView tvReleaseDetails;
    private Button btnCheckUpdates;

    private TextView tvQuartzStatus;
    private Button btnPickQuartz;
    private ProgressBar pbQuartzCopy;

    private RadioGroup rgMode;
    private RadioButton rbFull;
    private RadioButton rbFast;
    private Button btnStartBuild;
    private Button btnCancelBuild;

    private ProgressBar pbBuild;
    private TextView tvBuildStage;
    private TextView tvLogConsole;
    private ScrollView svLogConsole;

    // Live state
    private final List<GitHubReleasesClient.ReleaseInfo> releases = new ArrayList<>();
    private GitHubReleasesClient.ReleaseInfo selectedRelease = null;
    private Map<String, String> lastStatus = null;
    private long logOffset = 0L;
    private boolean importingQuartz = false;
    private boolean notifiedReady = false;
    private boolean activePoll = false;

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

    private int dp(int v) {
        return (int) TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics());
    }

    private void buildUi() {
        ScrollView rootScroll = new ScrollView(this);
        rootScroll.setFillViewport(true);
        rootScroll.setBackgroundColor(Color.parseColor("#111318"));

        LinearLayout outer = new LinearLayout(this);
        outer.setOrientation(LinearLayout.VERTICAL);
        outer.setGravity(Gravity.CENTER_HORIZONTAL);
        outer.setPadding(dp(24), dp(20), dp(24), dp(28));
        rootScroll.addView(outer, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout container = new LinearLayout(this);
        container.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams containerLp = new LinearLayout.LayoutParams(
                dp(860), ViewGroup.LayoutParams.WRAP_CONTENT);
        // Adapt smoothly on narrower windows
        int screenW = getResources().getDisplayMetrics().widthPixels;
        if (screenW < dp(908)) {
            containerLp.width = ViewGroup.LayoutParams.MATCH_PARENT;
        }
        outer.addView(container, containerLp);

        // Header bar
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams hdrLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        hdrLp.bottomMargin = dp(16);
        container.addView(header, hdrLp);

        LinearLayout titleCol = new LinearLayout(this);
        titleCol.setOrientation(LinearLayout.VERTICAL);
        header.addView(titleCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView tvTitle = new TextView(this);
        tvTitle.setText("Googlebook OS Updater");
        tvTitle.setTextColor(Color.parseColor("#F1F3F6"));
        tvTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 24);
        tvTitle.setTypeface(Typeface.DEFAULT_BOLD);
        titleCol.addView(tvTitle);

        TextView tvSub = new TextView(this);
        tvSub.setText("Lenovo ThinkPad X13s • On-Device Open-Source Prebuilt Updater");
        tvSub.setTextColor(Color.parseColor("#9AA4B2"));
        tvSub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        titleCol.addView(tvSub);

        btnCheckUpdates = makeButton("Check Updates", R.drawable.btn_secondary);
        btnCheckUpdates.setOnClickListener(v -> fetchGitHubReleases());
        LinearLayout.LayoutParams b1 = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        b1.rightMargin = dp(8);
        header.addView(btnCheckUpdates, b1);

        Button btnLicenses = makeButton("Licenses", R.drawable.btn_secondary);
        btnLicenses.setOnClickListener(v -> showLicensesDialog());
        header.addView(btnLicenses, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Daemon warning banner (hidden when connected)
        tvDaemonWarning = new TextView(this);
        tvDaemonWarning.setBackgroundColor(Color.parseColor("#3D1E22"));
        tvDaemonWarning.setTextColor(Color.parseColor("#FFB4B4"));
        tvDaemonWarning.setPadding(dp(14), dp(10), dp(14), dp(10));
        tvDaemonWarning.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        tvDaemonWarning.setVisibility(View.GONE);
        LinearLayout.LayoutParams warnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        warnLp.bottomMargin = dp(12);
        container.addView(tvDaemonWarning, warnLp);

        // Ready-to-Install banner card (shown prominently when update is staged)
        cardReady = makeCard(R.drawable.card_bg_ready);
        cardReady.setVisibility(View.GONE);
        container.addView(cardReady, cardLp());

        TextView tvReadyTitle = makeSectionTitle("Update Ready — Reboot to Finish Installing");
        tvReadyTitle.setTextColor(Color.parseColor("#6EE7B7"));
        cardReady.addView(tvReadyTitle);

        tvReadySubtitle = makeBodyText(
                "Your updated Googlebook OS image has been built and SHA-256 verified on-device. "
                        + "Reboot now to apply it automatically in Stage-0 before Android starts. "
                        + "Your apps and user data are preserved, and a rollback backup is saved on ESP.");
        cardReady.addView(tvReadySubtitle);

        LinearLayout readyBtns = new LinearLayout(this);
        readyBtns.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams rbLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        rbLp.topMargin = dp(12);
        cardReady.addView(readyBtns, rbLp);

        btnRebootInstall = makeButton("Reboot & Install Now", R.drawable.btn_success);
        btnRebootInstall.setOnClickListener(v -> confirmAndReboot());
        LinearLayout.LayoutParams rbiLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        rbiLp.rightMargin = dp(10);
        readyBtns.addView(btnRebootInstall, rbiLp);

        btnDiscardStaged = makeButton("Discard Staged Update", R.drawable.btn_secondary);
        btnDiscardStaged.setOnClickListener(v -> discardStagedUpdate());
        readyBtns.addView(btnDiscardStaged, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Card 1: Installed System
        LinearLayout cardInstalled = makeCard(R.drawable.card_bg);
        container.addView(cardInstalled, cardLp());
        cardInstalled.addView(makeSectionTitle("Installed System"));
        tvInstalledSummary = makeBodyText("Connecting to gbos_updaterd...");
        cardInstalled.addView(tvInstalledSummary);
        tvLastResult = makeBodyText("");
        tvLastResult.setTextColor(Color.parseColor("#6EE7B7"));
        tvLastResult.setVisibility(View.GONE);
        cardInstalled.addView(tvLastResult);

        // Card 2: Step 1 — Prebuilt Modules Release
        LinearLayout cardRelease = makeCard(R.drawable.card_bg);
        container.addView(cardRelease, cardLp());
        cardRelease.addView(makeSectionTitle("1. Select Open-Source Prebuilt Release (GitHub)"));

        spReleases = new Spinner(this);
        LinearLayout.LayoutParams spLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        spLp.topMargin = dp(6);
        spLp.bottomMargin = dp(8);
        cardRelease.addView(spReleases, spLp);
        spReleases.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            @Override
            public void onItemSelected(AdapterView<?> parent, View view, int pos, long id) {
                if (pos >= 0 && pos < releases.size()) {
                    selectedRelease = releases.get(pos);
                    updateReleaseDetailsText();
                    updateButtonsEnabled();
                }
            }

            @Override
            public void onNothingSelected(AdapterView<?> parent) {
                selectedRelease = null;
                updateButtonsEnabled();
            }
        });

        tvReleaseDetails = makeBodyText("Checking https://github.com/" + GitHubReleasesClient.DEFAULT_REPO + " releases...");
        cardRelease.addView(tvReleaseDetails);

        // Card 3: Step 2 — Googlebook OS (quartz) Recovery Image
        LinearLayout cardQuartz = makeCard(R.drawable.card_bg);
        container.addView(cardQuartz, cardLp());
        cardQuartz.addView(makeSectionTitle("2. Provide Googlebook OS (quartz) Recovery Image"));
        tvQuartzStatus = makeBodyText(
                "No quartz recovery .zip cached yet. Select your downloaded official quartz recovery.zip "
                        + "(stays strictly on-device; never uploaded).");
        cardQuartz.addView(tvQuartzStatus);

        pbQuartzCopy = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        pbQuartzCopy.setIndeterminate(true);
        pbQuartzCopy.setVisibility(View.GONE);
        LinearLayout.LayoutParams pqLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(6));
        pqLp.topMargin = dp(8);
        cardQuartz.addView(pbQuartzCopy, pqLp);

        btnPickQuartz = makeButton("Select quartz recovery.zip", R.drawable.btn_secondary);
        btnPickQuartz.setOnClickListener(v -> launchQuartzPicker());
        LinearLayout.LayoutParams pqBtnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        pqBtnLp.topMargin = dp(10);
        cardQuartz.addView(btnPickQuartz, pqBtnLp);

        // Card 4: Step 3 — Build & Stage Update
        LinearLayout cardBuild = makeCard(R.drawable.card_bg);
        container.addView(cardBuild, cardLp());
        cardBuild.addView(makeSectionTitle("3. Build & Stage Update On-Device"));

        rgMode = new RadioGroup(this);
        rgMode.setOrientation(RadioGroup.VERTICAL);
        rbFull = new RadioButton(this);
        rbFull.setText("Full OS Update — Kernel, drivers, Turnip, HALs + re-patched system/vendor (keeps user data)");
        rbFull.setTextColor(Color.parseColor("#E5E7EB"));
        rbFull.setChecked(true);
        rgMode.addView(rbFull);

        rbFast = new RadioButton(this);
        rbFast.setText("Fast Boot/Driver Update — Kernel, initramfs, Turnip, HALs & Stage-0 only (~15s; keeps super & user data)");
        rbFast.setTextColor(Color.parseColor("#E5E7EB"));
        rgMode.addView(rbFast);
        cardBuild.addView(rgMode);

        LinearLayout buildBtns = new LinearLayout(this);
        buildBtns.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams bbLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        bbLp.topMargin = dp(12);
        cardBuild.addView(buildBtns, bbLp);

        btnStartBuild = makeButton("Download & Build Update", R.drawable.btn_primary);
        btnStartBuild.setOnClickListener(v -> startUpdateFlow());
        LinearLayout.LayoutParams sbLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        sbLp.rightMargin = dp(10);
        buildBtns.addView(btnStartBuild, sbLp);

        btnCancelBuild = makeButton("Cancel", R.drawable.btn_secondary);
        btnCancelBuild.setVisibility(View.GONE);
        btnCancelBuild.setOnClickListener(v -> cancelUpdateFlow());
        buildBtns.addView(btnCancelBuild, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        pbBuild = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        pbBuild.setMax(100);
        pbBuild.setProgress(0);
        LinearLayout.LayoutParams pbLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(8));
        pbLp.topMargin = dp(14);
        cardBuild.addView(pbBuild, pbLp);

        tvBuildStage = makeBodyText("Ready");
        tvBuildStage.setTextColor(Color.parseColor("#93C5FD"));
        cardBuild.addView(tvBuildStage);

        // Monospace live build log console
        svLogConsole = new ScrollView(this);
        svLogConsole.setBackgroundColor(Color.parseColor("#0B0D11"));
        svLogConsole.setPadding(dp(10), dp(8), dp(10), dp(8));
        LinearLayout.LayoutParams logLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(220));
        logLp.topMargin = dp(10);
        cardBuild.addView(svLogConsole, logLp);

        tvLogConsole = new TextView(this);
        tvLogConsole.setTextColor(Color.parseColor("#CBD5E1"));
        tvLogConsole.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f);
        tvLogConsole.setTypeface(Typeface.MONOSPACE);
        tvLogConsole.setText("Build output will appear here...\n");
        svLogConsole.addView(tvLogConsole, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        setContentView(rootScroll);
    }

    private LinearLayout makeCard(int bgRes) {
        LinearLayout ll = new LinearLayout(this);
        ll.setOrientation(LinearLayout.VERTICAL);
        ll.setBackgroundResource(bgRes);
        ll.setPadding(dp(18), dp(14), dp(18), dp(16));
        return ll;
    }

    private LinearLayout.LayoutParams cardLp() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(14);
        return lp;
    }

    private TextView makeSectionTitle(String text) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(Color.parseColor("#F1F3F6"));
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        tv.setTypeface(Typeface.DEFAULT_BOLD);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(6);
        tv.setLayoutParams(lp);
        return tv;
    }

    private TextView makeBodyText(String text) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(Color.parseColor("#9AA4B2"));
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        tv.setLineSpacing(dp(2), 1.0f);
        return tv;
    }

    private Button makeButton(String label, int bgRes) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextColor(Color.WHITE);
        b.setBackgroundResource(bgRes);
        b.setPadding(dp(16), dp(8), dp(16), dp(8));
        b.setMinimumHeight(dp(40));
        return b;
    }

    private void fetchGitHubReleases() {
        btnCheckUpdates.setEnabled(false);
        tvReleaseDetails.setText("Fetching open-source prebuilt releases from GitHub...");
        bg.execute(() -> {
            try {
                List<GitHubReleasesClient.ReleaseInfo> list =
                        GitHubReleasesClient.fetchReleases(GitHubReleasesClient.DEFAULT_REPO);
                ui.post(() -> {
                    btnCheckUpdates.setEnabled(true);
                    releases.clear();
                    releases.addAll(list);
                    ArrayAdapter<GitHubReleasesClient.ReleaseInfo> adapter = new ArrayAdapter<>(
                            this, android.R.layout.simple_spinner_item, releases);
                    adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
                    spReleases.setAdapter(adapter);
                    if (releases.isEmpty()) {
                        selectedRelease = null;
                        tvReleaseDetails.setText(
                                "No published prebuilt releases found yet on github.com/"
                                        + GitHubReleasesClient.DEFAULT_REPO
                                        + ". Push to main or run the 'Build & Publish X13s Open-Source Prebuilts' workflow.");
                    } else {
                        selectedRelease = releases.get(0);
                        updateReleaseDetailsText();
                    }
                    updateButtonsEnabled();
                });
            } catch (Exception e) {
                ui.post(() -> {
                    btnCheckUpdates.setEnabled(true);
                    tvReleaseDetails.setText("Failed checking GitHub Releases: " + e.getMessage());
                    updateButtonsEnabled();
                });
            }
        });
    }

    private void updateReleaseDetailsText() {
        if (selectedRelease == null) return;
        String curSha = lastStatus != null ? lastStatus.getOrDefault("CUR_GBOS_GIT_SHA", "") : "";
        String curTag = lastStatus != null ? lastStatus.getOrDefault("CUR_GBOS_RELEASE_TAG", "") : "";
        boolean sameBuild = !curSha.isEmpty() && !selectedRelease.gitShortSha.isEmpty()
                && curSha.startsWith(selectedRelease.gitShortSha);
        String badge = sameBuild ? " (Matches installed commit)" : " (Update available)";
        String sizeStr = selectedRelease.bundleSize > 0
                ? String.format(Locale.US, "%.1f MiB", selectedRelease.bundleSize / (1024.0 * 1024.0))
                : "unknown size";
        tvReleaseDetails.setText(
                "Release: " + selectedRelease.title + badge + "\n"
                        + "Commit: " + (selectedRelease.gitShortSha.isEmpty() ? "n/a" : selectedRelease.gitShortSha)
                        + "   •   Kernel: " + (selectedRelease.kernelVer.isEmpty() ? "6.12 LTS" : selectedRelease.kernelVer)
                        + "   •   Bundle: " + sizeStr + "\n"
                        + "Contains strictly open-source components (GPLv2 Linux kernel, MIT Mesa Turnip, X13s HALs & LICENSES/)."
                        + (!curTag.isEmpty() ? "  Installed: " + curTag : ""));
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
                ui.post(() -> applyStatus(st, finalChunk));
            } catch (Exception e) {
                ui.post(() -> {
                    tvDaemonWarning.setVisibility(View.VISIBLE);
                    tvDaemonWarning.setText(
                            "Cannot connect to gbos_updaterd (/dev/socket/gbos_updater): " + e.getMessage()
                                    + "\nMake sure you are booted into a Googlebook OS X13s build with gbos_updaterd enabled.");
                    updateButtonsEnabled();
                });
            }
        });
    }

    private void applyStatus(Map<String, String> st, DaemonClient.LogChunk chunk) {
        lastStatus = st;
        tvDaemonWarning.setVisibility(View.GONE);

        String tag = st.getOrDefault("CUR_GBOS_RELEASE_TAG", "dev");
        String sha = st.getOrDefault("CUR_GBOS_GIT_SHA", "unknown");
        String kver = st.getOrDefault("CUR_KERNEL_VER", "unknown");
        String bdate = st.getOrDefault("CUR_BUILD_DATE", "unknown");
        String el2 = "1".equals(st.getOrDefault("CUR_EL2_ENABLED", "0")) ? "Enabled" : "EL1";
        String tcbl = "1".equals(st.getOrDefault("HAS_TCBLAUNCH", "0"))
                ? "Detected (auto-preserved)" : "Not installed";
        String freeMib = st.getOrDefault("DATA_FREE_MIB", "?");
        String batt = st.getOrDefault("BATTERY_PCT", "?");
        String ac = "1".equals(st.getOrDefault("AC_ONLINE", "0")) ? "AC Power" : "Battery";

        tvInstalledSummary.setText(
                "Release: " + tag + " (" + sha + ")   •   Kernel: " + kver + "\n"
                        + "Built: " + bdate + "   •   EL2/KVM: " + el2 + "   •   tcblaunch.exe: " + tcbl + "\n"
                        + "Storage: " + freeMib + " MiB free on /data   •   Power: " + batt + "% (" + ac + ")");

        String lastRes = st.getOrDefault("LAST_STATUS", "");
        if (!lastRes.isEmpty()) {
            tvLastResult.setVisibility(View.VISIBLE);
            if ("SUCCESS".equals(lastRes)) {
                tvLastResult.setTextColor(Color.parseColor("#6EE7B7"));
                tvLastResult.setText("Last self-update (" + st.getOrDefault("LAST_RELEASE_TAG", "")
                        + ") was installed successfully!");
            } else {
                tvLastResult.setTextColor(Color.parseColor("#FCA5A5"));
                tvLastResult.setText("Last self-update failed: " + st.getOrDefault("LAST_REASON", "unknown"));
            }
        } else {
            tvLastResult.setVisibility(View.GONE);
        }

        boolean hasQuartz = "1".equals(st.getOrDefault("CACHED_QUARTZ", "0"));
        if (!importingQuartz) {
            if (hasQuartz) {
                long qBytes = 0;
                try {
                    qBytes = Long.parseLong(st.getOrDefault("CACHED_QUARTZ_BYTES", "0"));
                } catch (NumberFormatException ignored) {
                }
                tvQuartzStatus.setTextColor(Color.parseColor("#6EE7B7"));
                tvQuartzStatus.setText(String.format(Locale.US,
                        "Quartz recovery.zip ready on-device (%.2f GiB cached in /data/gbos-updater/). "
                                + "You can reuse this image or pick a newer recovery.zip.",
                        qBytes / (1024.0 * 1024.0 * 1024.0)));
                btnPickQuartz.setText("Replace quartz recovery.zip");
            } else {
                tvQuartzStatus.setTextColor(Color.parseColor("#FCD34D"));
                tvQuartzStatus.setText(
                        "Required: Select your locally downloaded Googlebook OS 'quartz' recovery.zip. "
                                + "It stays strictly on-device and is never uploaded.");
                btnPickQuartz.setText("Select quartz recovery.zip");
            }
        }

        String state = st.getOrDefault("STATE", "IDLE");
        int progress = 0;
        try {
            progress = Integer.parseInt(st.getOrDefault("PROGRESS", "0"));
        } catch (NumberFormatException ignored) {
        }
        String stageMsg = st.getOrDefault("STAGE_MSG", "Ready");

        pbBuild.setProgress(progress);
        tvBuildStage.setText(stageMsg + ("RUNNING".equals(state) ? " (" + progress + "%)" : ""));
        if ("ERROR".equals(state)) {
            tvBuildStage.setTextColor(Color.parseColor("#FCA5A5"));
        } else if ("STAGED".equals(state)) {
            tvBuildStage.setTextColor(Color.parseColor("#6EE7B7"));
        } else {
            tvBuildStage.setTextColor(Color.parseColor("#93C5FD"));
        }

        boolean isRunning = "RUNNING".equals(state);
        boolean isStaged = "STAGED".equals(state) || "1".equals(st.getOrDefault("PENDING_UPDATE", "0"));
        btnCancelBuild.setVisibility(isRunning ? View.VISIBLE : View.GONE);

        if (isStaged && !isRunning) {
            cardReady.setVisibility(View.VISIBLE);
            String stagedTag = st.getOrDefault("STAGED_RELEASE_TAG", "new build");
            boolean stagedSuper = "1".equals(st.getOrDefault("STAGED_HAS_SUPER", "0"));
            tvReadySubtitle.setText(
                    "Release '" + stagedTag + "' (" + (stagedSuper ? "Full OS + super" : "Fast Boot/Driver")
                            + ") is built and SHA-256 verified! Reboot now to apply it automatically in Stage-0. "
                            + "Your apps and user data are kept intact, and a rollback backup is saved on ESP.");
            if (!notifiedReady) {
                notifiedReady = true;
                postUpdateReadyNotification(stagedTag);
            }
        } else {
            cardReady.setVisibility(View.GONE);
            if (isRunning) notifiedReady = false;
        }

        if (chunk != null && chunk.text != null && !chunk.text.isEmpty()) {
            if (logOffset == 0L) {
                tvLogConsole.setText(chunk.text);
            } else {
                tvLogConsole.append(chunk.text);
            }
            logOffset = chunk.nextOffset;
            svLogConsole.post(() -> svLogConsole.fullScroll(View.FOCUS_DOWN));
        }

        updateReleaseDetailsText();
        updateButtonsEnabled();
    }

    private void updateButtonsEnabled() {
        boolean daemonOk = lastStatus != null;
        boolean isRunning = daemonOk && "RUNNING".equals(lastStatus.get("STATE"));
        boolean hasQuartz = daemonOk && "1".equals(lastStatus.get("CACHED_QUARTZ"));
        btnPickQuartz.setEnabled(daemonOk && !isRunning && !importingQuartz);
        rbFull.setEnabled(!isRunning);
        rbFast.setEnabled(!isRunning);
        btnStartBuild.setEnabled(daemonOk && !isRunning && !importingQuartz && hasQuartz && selectedRelease != null);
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
        pbQuartzCopy.setVisibility(View.VISIBLE);
        tvQuartzStatus.setTextColor(Color.parseColor("#93C5FD"));
        tvQuartzStatus.setText("Copying selected quartz recovery.zip into updater workspace...");
        updateButtonsEnabled();

        bg.execute(() -> {
            File tmp = new File(getFilesDir(), "quartz-import.zip");
            try {
                try (InputStream is = getContentResolver().openInputStream(uri);
                     FileOutputStream fos = new FileOutputStream(tmp)) {
                    if (is == null) throw new Exception("Unable to open selected file stream");
                    byte[] buf = new byte[1024 * 1024];
                    int n;
                    while ((n = is.read(buf)) > 0) {
                        fos.write(buf, 0, n);
                    }
                    fos.getFD().sync();
                }
                ui.post(() -> tvQuartzStatus.setText("Verifying ZIP header & importing into /data/gbos-updater/..."));
                DaemonClient.importQuartz(tmp.getAbsolutePath());
                ui.post(() -> {
                    importingQuartz = false;
                    pbQuartzCopy.setVisibility(View.GONE);
                    Toast.makeText(this, "Quartz recovery.zip imported!", Toast.LENGTH_SHORT).show();
                    refreshStatusAndLogs();
                });
            } catch (Exception e) {
                tmp.delete();
                ui.post(() -> {
                    importingQuartz = false;
                    pbQuartzCopy.setVisibility(View.GONE);
                    tvQuartzStatus.setTextColor(Color.parseColor("#FCA5A5"));
                    tvQuartzStatus.setText("Failed importing quartz recovery.zip: " + e.getMessage());
                    updateButtonsEnabled();
                });
            }
        });
    }

    private void startUpdateFlow() {
        if (selectedRelease == null || lastStatus == null) return;
        final GitHubReleasesClient.ReleaseInfo rel = selectedRelease;
        final String mode = rbFull.isChecked() ? "full" : "fast";
        final boolean needRootfs = !"1".equals(lastStatus.get("HAS_ROOTFS"));

        logOffset = 0L;
        notifiedReady = false;
        tvLogConsole.setText("");
        pbBuild.setProgress(1);
        tvBuildStage.setTextColor(Color.parseColor("#93C5FD"));
        tvBuildStage.setText(needRootfs
                ? "First-time setup: downloading Alpine aarch64 assembly tools (~3.5 MiB)..."
                : "Starting on-device update build...");
        btnStartBuild.setEnabled(false);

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
                    tvBuildStage.setTextColor(Color.parseColor("#FCA5A5"));
                    tvBuildStage.setText("Error starting update: " + e.getMessage());
                    updateButtonsEnabled();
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
                ui.post(() -> Toast.makeText(this, "Cancel failed: " + e.getMessage(), Toast.LENGTH_LONG).show());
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
                ui.post(() -> Toast.makeText(this, "Clear failed: " + e.getMessage(), Toast.LENGTH_LONG).show());
            }
        });
    }

    private void confirmAndReboot() {
        new AlertDialog.Builder(this)
                .setTitle("Reboot & Install Update?")
                .setMessage("Your ThinkPad X13s will reboot into Stage-0, verify checksums, flash the new Googlebook OS image (keeping your apps and data), and automatically boot into the updated system.")
                .setPositiveButton("Reboot & Install", (d, w) -> bg.execute(() -> {
                    try {
                        DaemonClient.rebootAndInstall();
                    } catch (Exception e) {
                        ui.post(() -> Toast.makeText(this, "Reboot failed: " + e.getMessage(), Toast.LENGTH_LONG).show());
                    }
                }))
                .setNegativeButton("Later", null)
                .show();
    }

    private void showLicensesDialog() {
        bg.execute(() -> {
            String text;
            try {
                text = DaemonClient.getLicenses();
            } catch (Exception e) {
                text = "Googlebook OS for ThinkPad X13s — Open-Source Licenses\n\n"
                        + "- Linux Kernel: GPL-2.0-only (corresponding patched source published on GitHub Releases)\n"
                        + "- Mesa Turnip & libdrm: MIT License\n"
                        + "- googlebook-x13s: https://github.com/Inderix/googlebook-x13s\n";
            }
            final String msg = text;
            ui.post(() -> new AlertDialog.Builder(this)
                    .setTitle("Open-Source Licenses & Notices")
                    .setMessage(msg)
                    .setPositiveButton("Close", null)
                    .show());
        });
    }

    private void ensureNotificationChannel() {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) {
            NotificationChannel ch = new NotificationChannel(
                    NOTIF_CHANNEL_ID, "System Updates", NotificationManager.IMPORTANCE_HIGH);
            ch.setDescription("Notifies when an on-device Googlebook OS update is ready to install on reboot.");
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
                .setContentTitle("Googlebook OS Update Ready")
                .setContentText("Release " + releaseTag + " is built and verified. Open to reboot & install.")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build();
        nm.notify(NOTIF_READY_ID, n);
    }
}
