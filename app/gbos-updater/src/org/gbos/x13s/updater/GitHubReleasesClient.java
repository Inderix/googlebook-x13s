package org.gbos.x13s.updater;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.List;

public final class GitHubReleasesClient {
    public static final String DEFAULT_REPO = "Inderix/googlebook-x13s";
    private static final String ALPINE_BASE =
            "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/";

    public static final class ReleaseInfo {
        public final String tag;
        public final String title;
        public final String publishedAt;
        public final String gitShortSha;
        public final String kernelVer;
        public final String bundleUrl;
        public final String bundleSha256;
        public final long bundleSize;
        public final String repoTarballUrl;

        public ReleaseInfo(
                String tag,
                String title,
                String publishedAt,
                String gitShortSha,
                String kernelVer,
                String bundleUrl,
                String bundleSha256,
                long bundleSize,
                String repoTarballUrl) {
            this.tag = tag;
            this.title = title;
            this.publishedAt = publishedAt;
            this.gitShortSha = gitShortSha;
            this.kernelVer = kernelVer;
            this.bundleUrl = bundleUrl;
            this.bundleSha256 = bundleSha256;
            this.bundleSize = bundleSize;
            this.repoTarballUrl = repoTarballUrl;
        }

        @Override
        public String toString() {
            StringBuilder sb = new StringBuilder();
            sb.append(tag);
            if (gitShortSha != null && !gitShortSha.isEmpty()) {
                sb.append(" (").append(gitShortSha).append(")");
            }
            if (kernelVer != null && !kernelVer.isEmpty()) {
                sb.append(" • Linux ").append(kernelVer);
            }
            return sb.toString();
        }
    }

    private static String httpGetString(String urlStr) throws IOException {
        HttpURLConnection conn = openConnection(urlStr);
        try {
            int code = conn.getResponseCode();
            if (code < 200 || code >= 300) {
                throw new IOException("HTTP " + code + " from " + urlStr);
            }
            try (InputStream is = new BufferedInputStream(conn.getInputStream());
                 ByteArrayOutputStream baos = new ByteArrayOutputStream()) {
                byte[] buf = new byte[16384];
                int n;
                while ((n = is.read(buf)) > 0) {
                    baos.write(buf, 0, n);
                }
                return baos.toString(StandardCharsets.UTF_8.name());
            }
        } finally {
            conn.disconnect();
        }
    }

    private static HttpURLConnection openConnection(String urlStr) throws IOException {
        String current = urlStr;
        for (int hops = 0; hops < 6; hops++) {
            HttpURLConnection conn = (HttpURLConnection) new URL(current).openConnection();
            conn.setInstanceFollowRedirects(false);
            conn.setConnectTimeout(15000);
            conn.setReadTimeout(30000);
            conn.setRequestProperty("User-Agent", "GbosUpdater-X13s/1.0");
            conn.setRequestProperty("Accept", "application/vnd.github+json");
            int code = conn.getResponseCode();
            if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                String loc = conn.getHeaderField("Location");
                conn.disconnect();
                if (loc == null || loc.isEmpty()) {
                    throw new IOException("Redirect without Location from " + current);
                }
                current = new URL(new URL(current), loc).toString();
                continue;
            }
            return conn;
        }
        throw new IOException("Too many redirects for " + urlStr);
    }

    public static List<ReleaseInfo> fetchReleases(String repo) throws IOException {
        String apiUrl = "https://api.github.com/repos/" + repo + "/releases?per_page=15";
        String body = httpGetString(apiUrl);
        List<ReleaseInfo> result = new ArrayList<>();
        try {
            JSONArray arr = new JSONArray(body);
            for (int i = 0; i < arr.length(); i++) {
                JSONObject rel = arr.getJSONObject(i);
                if (rel.optBoolean("draft", false)) continue;

                String tag = rel.optString("tag_name", "");
                String title = rel.optString("name", tag);
                String publishedAt = rel.optString("published_at", "");
                JSONArray assets = rel.optJSONArray("assets");
                if (assets == null) continue;

                String metaUrl = null;
                String bundleUrl = null;
                String shaAssetUrl = null;
                long bundleSize = 0;

                for (int j = 0; j < assets.length(); j++) {
                    JSONObject a = assets.getJSONObject(j);
                    String name = a.optString("name", "");
                    String dl = a.optString("browser_download_url", "");
                    if ("release-metadata.json".equals(name)) {
                        metaUrl = dl;
                    } else if (name.startsWith("gbos-x13s-prebuilts") && name.endsWith(".tar.zst")) {
                        if (bundleUrl == null || name.contains(tag)) {
                            bundleUrl = dl;
                            bundleSize = a.optLong("size", 0);
                        }
                    } else if (name.startsWith("gbos-x13s-prebuilts") && name.endsWith(".tar.zst.sha256")) {
                        if (shaAssetUrl == null || name.contains(tag)) {
                            shaAssetUrl = dl;
                        }
                    }
                }

                if (bundleUrl == null) continue;

                String gitShortSha = "";
                String kernelVer = "";
                String bundleSha256 = "";
                String repoTarballUrl = "https://github.com/" + repo + "/archive/refs/tags/" + tag + ".tar.gz";

                if (metaUrl != null) {
                    try {
                        JSONObject meta = new JSONObject(httpGetString(metaUrl));
                        gitShortSha = meta.optString("git_short_sha", "");
                        kernelVer = meta.optString("kernel_ver", "");
                        bundleSha256 = meta.optString("bundle_sha256", "");
                        String metaRepo = meta.optString("repo_tarball_url", "");
                        if (!metaRepo.isEmpty()) repoTarballUrl = metaRepo;
                        long metaSz = meta.optLong("bundle_size", 0);
                        if (metaSz > 0) bundleSize = metaSz;
                    } catch (Exception ignored) {
                    }
                }

                if (bundleSha256.isEmpty() && shaAssetUrl != null) {
                    try {
                        String shaTxt = httpGetString(shaAssetUrl).trim();
                        int sp = shaTxt.indexOf(' ');
                        bundleSha256 = (sp > 0) ? shaTxt.substring(0, sp).trim() : shaTxt;
                    } catch (Exception ignored) {
                    }
                }

                result.add(new ReleaseInfo(
                        tag, title, publishedAt, gitShortSha, kernelVer,
                        bundleUrl, bundleSha256, bundleSize, repoTarballUrl));
            }
        } catch (JSONException e) {
            throw new IOException("Invalid GitHub Releases JSON: " + e.getMessage(), e);
        }
        return result;
    }

    /**
     * Downloads the latest official Alpine Linux aarch64 minirootfs (~3.5 MiB)
     * over HTTPS and verifies its SHA-256 against latest-releases.yaml.
     */
    public static File downloadVerifiedAlpineMinirootfs(File destDir) throws IOException {
        String yaml = httpGetString(ALPINE_BASE + "latest-releases.yaml");
        String fileName = null;
        String expectedSha = null;
        boolean inMinirootfs = false;

        for (String rawLine : yaml.split("\n")) {
            String line = rawLine.trim();
            if (line.startsWith("- ")) {
                inMinirootfs = false;
            }
            if (line.contains("flavor: alpine-minirootfs")) {
                inMinirootfs = true;
            }
            if (inMinirootfs) {
                if (line.startsWith("file:")) {
                    fileName = line.substring(5).trim().replace("\"", "");
                } else if (line.startsWith("sha256:")) {
                    expectedSha = line.substring(7).trim().replace("\"", "");
                }
                if (fileName != null && expectedSha != null) break;
            }
        }

        if (fileName == null || expectedSha == null) {
            throw new IOException("Could not parse alpine-minirootfs entry from latest-releases.yaml");
        }

        File out = new File(destDir, "alpine-minirootfs.tar.gz");
        HttpURLConnection conn = openConnection(ALPINE_BASE + fileName);
        try {
            int code = conn.getResponseCode();
            if (code < 200 || code >= 300) {
                throw new IOException("HTTP " + code + " downloading " + fileName);
            }
            MessageDigest md;
            try {
                md = MessageDigest.getInstance("SHA-256");
            } catch (NoSuchAlgorithmException e) {
                throw new IOException(e);
            }
            try (InputStream is = new BufferedInputStream(conn.getInputStream());
                 FileOutputStream fos = new FileOutputStream(out)) {
                byte[] buf = new byte[32768];
                int n;
                while ((n = is.read(buf)) > 0) {
                    md.update(buf, 0, n);
                    fos.write(buf, 0, n);
                }
            }
            String gotSha = bytesToHex(md.digest());
            if (!gotSha.equalsIgnoreCase(expectedSha)) {
                out.delete();
                throw new IOException("Alpine minirootfs SHA-256 mismatch (" + gotSha + " != " + expectedSha + ")");
            }
        } finally {
            conn.disconnect();
        }
        return out;
    }

    private static String bytesToHex(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(Character.forDigit((b >> 4) & 0xF, 16));
            sb.append(Character.forDigit(b & 0xF, 16));
        }
        return sb.toString();
    }
}
