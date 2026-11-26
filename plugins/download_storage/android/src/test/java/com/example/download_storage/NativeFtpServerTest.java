package com.example.download_storage;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import org.junit.Test;

public final class NativeFtpServerTest {
    @Test
    public void servesAuthenticatedPassiveDirectoryListing() throws Exception {
        FakeStorage storage = new FakeStorage();
        AtomicBoolean sawRunning = new AtomicBoolean();
        NativeFtpServer server = new NativeFtpServer(
                storage,
                (isRunning, port, message) -> {
                    if (isRunning) {
                        sawRunning.set(true);
                    }
                },
                true,
                0,
                0,
                0,
                0
        );

        int port = server.start();
        try (Socket control = new Socket("127.0.0.1", port)) {
            control.setSoTimeout(3000);
            BufferedReader replies = new BufferedReader(new InputStreamReader(
                    control.getInputStream(),
                    StandardCharsets.UTF_8
            ));
            BufferedWriter commands = new BufferedWriter(new OutputStreamWriter(
                    control.getOutputStream(),
                    StandardCharsets.UTF_8
            ));

            assertEquals("220 Media FTP service ready", replies.readLine());
            assertEquals("530 Please login with USER and PASS", command(
                    commands,
                    replies,
                    "LIST"
            ));
            assertEquals("331 Password required", command(commands, replies, "USER test-user"));
            assertEquals("530 Login incorrect", command(commands, replies, "PASS wrong"));
            assertEquals("331 Password required", command(commands, replies, "USER test-user"));
            assertEquals("230 Login successful", command(commands, replies, "PASS test-password"));
            assertEquals("200 OK", command(commands, replies, "NOOP"));

            String passiveReply = command(commands, replies, "EPSV");
            Matcher passivePort = Pattern.compile("\\|\\|\\|(\\d+)\\|\\)")
                    .matcher(passiveReply);
            assertTrue(passiveReply.startsWith("229 "));
            assertTrue(passivePort.find());

            send(commands, "NLST");
            assertEquals("150 Opening data connection for directory listing", replies.readLine());
            try (Socket data = new Socket(
                    "127.0.0.1",
                    Integer.parseInt(passivePort.group(1))
            )) {
                BufferedReader listing = new BufferedReader(new InputStreamReader(
                        data.getInputStream(),
                        StandardCharsets.UTF_8
                ));
                assertEquals("sample.txt", listing.readLine());
                assertEquals(null, listing.readLine());
            }
            assertEquals("226 Directory transfer complete", replies.readLine());
            assertEquals("221 Goodbye", command(commands, replies, "QUIT"));
        } finally {
            server.stop();
        }

        assertTrue(sawRunning.get());
        assertFalse(server.isRunning());
    }

    @Test
    public void notifiesListenerAfterStoredFileIsPublished() throws Exception {
        FakeStorage storage = new FakeStorage();
        AtomicReference<String> publishedPath = new AtomicReference<>();
        NativeFtpServer server = new NativeFtpServer(
                storage,
                new NativeFtpServer.Listener() {
                    @Override
                    public void onStatus(boolean running, int port, String message) {
                    }

                    @Override
                    public void onFilePublished(String path) {
                        publishedPath.set(path);
                    }
                },
                true,
                0,
                0,
                0,
                0
        );

        int port = server.start();
        try (Socket control = new Socket("127.0.0.1", port)) {
            control.setSoTimeout(3000);
            BufferedReader replies = new BufferedReader(new InputStreamReader(
                    control.getInputStream(),
                    StandardCharsets.UTF_8
            ));
            BufferedWriter commands = new BufferedWriter(new OutputStreamWriter(
                    control.getOutputStream(),
                    StandardCharsets.UTF_8
            ));
            assertEquals("220 Media FTP service ready", replies.readLine());
            assertEquals("331 Password required", command(commands, replies, "USER test-user"));
            assertEquals("230 Login successful", command(commands, replies, "PASS test-password"));

            String passiveReply = command(commands, replies, "EPSV");
            Matcher passivePort = Pattern.compile("\\|\\|\\|(\\d+)\\|\\)")
                    .matcher(passiveReply);
            assertTrue(passivePort.find());

            send(commands, "STOR .receiver/jobs/job_1.json");
            assertEquals("150 Opening binary data connection", replies.readLine());
            try (Socket data = new Socket(
                    "127.0.0.1",
                    Integer.parseInt(passivePort.group(1))
            )) {
                data.getOutputStream().write("{\"url\":\"https://example.test/a.mp4\"}"
                        .getBytes(StandardCharsets.UTF_8));
            }
            assertEquals("226 Transfer complete", replies.readLine());
            assertEquals(".receiver/jobs/job_1.json", publishedPath.get());
            assertEquals(".receiver/jobs/job_1.json", storage.lastStoredPath);
            assertEquals(
                    "{\"url\":\"https://example.test/a.mp4\"}",
                    storage.lastStoredContent
            );
            assertEquals("221 Goodbye", command(commands, replies, "QUIT"));
        } finally {
            server.stop();
        }
    }

    private static String command(
            BufferedWriter commands,
            BufferedReader replies,
            String command
    ) throws Exception {
        send(commands, command);
        return replies.readLine();
    }

    private static void send(BufferedWriter commands, String command) throws Exception {
        commands.write(command);
        commands.write("\r\n");
        commands.flush();
    }

    private static final class FakeStorage implements NativeFtpServer.Storage {
        private final Map<Integer, ByteArrayInputStream> readers = new HashMap<>();
        private final Map<Integer, ByteArrayOutputStream> writers = new HashMap<>();
        private final Map<Integer, String> writerPaths = new HashMap<>();
        private int nextId;
        String lastStoredPath;
        String lastStoredContent;

        @Override
        public Map<String, String> getCredentials() {
            Map<String, String> result = new HashMap<>();
            result.put("username", "test-user");
            result.put("password", "test-password");
            return result;
        }

        @Override
        public List<Map<String, Object>> listDirectory(String path) {
            List<Map<String, Object>> items = new ArrayList<>();
            Map<String, Object> file = new HashMap<>();
            file.put("name", "sample.txt");
            file.put("isDirectory", false);
            file.put("size", 4);
            file.put("lastModified", 0);
            items.add(file);
            return items;
        }

        @Override
        public Map<String, Object> stat(String path) {
            Map<String, Object> item = new HashMap<>();
            item.put("name", "sample.txt");
            item.put("isDirectory", false);
            item.put("size", 4);
            item.put("lastModified", 0);
            return item;
        }

        @Override
        public int startReading(String path, long offset) {
            int id = ++nextId;
            readers.put(id, new ByteArrayInputStream(
                    "data".getBytes(StandardCharsets.UTF_8),
                    (int) offset,
                    4 - (int) offset
            ));
            return id;
        }

        @Override
        public byte[] readChunk(int readerId, int maxBytes) throws Exception {
            ByteArrayInputStream input = readers.get(readerId);
            byte[] buffer = new byte[maxBytes];
            int count = input.read(buffer);
            if (count < 0) return null;
            return java.util.Arrays.copyOf(buffer, count);
        }

        @Override
        public void closeReading(int readerId) {
            readers.remove(readerId);
        }

        @Override
        public int startWriting(String path, boolean append, long offset) {
            int id = ++nextId;
            writers.put(id, new ByteArrayOutputStream());
            writerPaths.put(id, path);
            return id;
        }

        @Override
        public void writeChunk(int writerId, byte[] bytes) throws Exception {
            writers.get(writerId).write(bytes);
        }

        @Override
        public void finishWriting(int writerId) {
            ByteArrayOutputStream writer = writers.remove(writerId);
            lastStoredPath = writerPaths.remove(writerId);
            lastStoredContent = new String(writer.toByteArray(), StandardCharsets.UTF_8);
        }

        @Override
        public void cancelWriting(int writerId) {
            writers.remove(writerId);
            writerPaths.remove(writerId);
        }

        @Override
        public void delete(String path) {
        }

        @Override
        public void makeDirectory(String path) {
        }

        @Override
        public void removeDirectory(String path) {
        }

        @Override
        public void rename(String source, String destination) {
        }
    }
}
