package org.gbos.x13s.updater;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;

public final class DaemonClient {
    private static final String SOCKET_PATH = "/dev/socket/gbos_updater";
    private static final int TIMEOUT_MS = 15000;

    public static final class LogChunk {
        public final long nextOffset;
        public final String text;

        public LogChunk(long nextOffset, String text) {
            this.nextOffset = nextOffset;
            this.text = text;
        }
    }

    private static LocalSocket connect(int timeoutMs) throws IOException {
        LocalSocket sock = new LocalSocket();
        sock.connect(new LocalSocketAddress(SOCKET_PATH, LocalSocketAddress.Namespace.FILESYSTEM));
        sock.setSoTimeout(timeoutMs);
        return sock;
    }

    public static Map<String, String> getStatus() throws IOException {
        Map<String, String> out = new LinkedHashMap<>();
        try (LocalSocket sock = connect(TIMEOUT_MS)) {
            OutputStream os = sock.getOutputStream();
            os.write("STATUS\n".getBytes(StandardCharsets.UTF_8));
            os.flush();

            BufferedReader br = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8));
            String line;
            while ((line = br.readLine()) != null) {
                if ("END".equals(line)) break;
                int eq = line.indexOf('=');
                if (eq > 0) {
                    out.put(line.substring(0, eq), line.substring(eq + 1));
                }
            }
        }
        return out;
    }

    public static String sendSimpleCommand(String cmd, int timeoutMs) throws IOException {
        try (LocalSocket sock = connect(timeoutMs)) {
            OutputStream os = sock.getOutputStream();
            os.write((cmd + "\n").getBytes(StandardCharsets.UTF_8));
            os.flush();

            BufferedReader br = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8));
            String resp = br.readLine();
            if (resp == null) {
                throw new IOException("Empty response from gbos_updaterd");
            }
            if (resp.startsWith("ERR ")) {
                throw new IOException(resp.substring(4));
            }
            return resp;
        }
    }

    public static long importQuartz(String path) throws IOException {
        // Copying 3-5 GiB zip across /data can take up to a couple minutes
        String resp = sendSimpleCommand("IMPORT_QUARTZ " + path, 600000);
        if (resp.startsWith("OK ")) {
            try {
                return Long.parseLong(resp.substring(3).trim());
            } catch (NumberFormatException ignored) {
                return 0L;
            }
        }
        return 0L;
    }

    public static long importRootfs(String path) throws IOException {
        String resp = sendSimpleCommand("IMPORT_ROOTFS " + path, 60000);
        if (resp.startsWith("OK ")) {
            try {
                return Long.parseLong(resp.substring(3).trim());
            } catch (NumberFormatException ignored) {
                return 0L;
            }
        }
        return 0L;
    }

    public static void startUpdate(
            String mode,
            String tag,
            String prebuiltUrl,
            String prebuiltSha256,
            String repoUrl) throws IOException {
        StringBuilder sb = new StringBuilder();
        sb.append("START_UPDATE")
          .append(" mode=").append(mode)
          .append(" tag=").append(tag)
          .append(" prebuilt_url=").append(prebuiltUrl)
          .append(" repo_url=").append(repoUrl);
        if (prebuiltSha256 != null && !prebuiltSha256.isEmpty()) {
            sb.append(" prebuilt_sha256=").append(prebuiltSha256);
        }
        sendSimpleCommand(sb.toString(), TIMEOUT_MS);
    }

    public static void cancelUpdate() throws IOException {
        sendSimpleCommand("CANCEL", TIMEOUT_MS);
    }

    public static void clearStaged() throws IOException {
        sendSimpleCommand("CLEAR_STAGED", TIMEOUT_MS);
    }

    public static void rebootAndInstall() throws IOException {
        sendSimpleCommand("REBOOT_INSTALL", TIMEOUT_MS);
    }

    public static LogChunk getLogs(long offset) throws IOException {
        try (LocalSocket sock = connect(TIMEOUT_MS)) {
            OutputStream os = sock.getOutputStream();
            os.write(("LOGS " + offset + "\n").getBytes(StandardCharsets.UTF_8));
            os.flush();

            BufferedReader br = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8));
            long nextOffset = offset;
            String first = br.readLine();
            if (first != null && first.startsWith("OFFSET=")) {
                try {
                    nextOffset = Long.parseLong(first.substring(7).trim());
                } catch (NumberFormatException ignored) {
                }
            }
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = br.readLine()) != null) {
                if ("END_LOGS".equals(line)) break;
                sb.append(line).append('\n');
            }
            return new LogChunk(nextOffset, sb.toString());
        }
    }

    public static String getLicenses() throws IOException {
        try (LocalSocket sock = connect(TIMEOUT_MS)) {
            OutputStream os = sock.getOutputStream();
            os.write("LICENSES\n".getBytes(StandardCharsets.UTF_8));
            os.flush();

            BufferedReader br = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = br.readLine()) != null) {
                if ("END_LICENSES".equals(line)) break;
                sb.append(line).append('\n');
            }
            return sb.toString();
        }
    }
}
