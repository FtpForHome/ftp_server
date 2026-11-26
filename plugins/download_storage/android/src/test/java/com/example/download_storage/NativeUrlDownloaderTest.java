package com.example.download_storage;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

import org.junit.Test;

public final class NativeUrlDownloaderTest {
    @Test
    public void followsHttpRedirectAndStreamsIntoNativeStorage() throws Exception {
        byte[] content = "native download body".getBytes(StandardCharsets.UTF_8);
        ServerSocket server = new ServerSocket(
                0,
                2,
                java.net.InetAddress.getByName("127.0.0.1")
        );
        AtomicReference<Exception> serverError = new AtomicReference<>();
        Thread serverThread = new Thread(() -> {
            try (Socket redirect = server.accept()) {
                readRequest(redirect);
                respond(redirect, "HTTP/1.1 302 Found\r\nLocation: /video\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n");
            } catch (Exception error) {
                serverError.set(error);
                return;
            }
            try (Socket video = server.accept()) {
                readRequest(video);
                OutputStream output = video.getOutputStream();
                output.write(("HTTP/1.1 200 OK\r\n"
                        + "Content-Disposition: attachment; filename=\"native-video.mp4\"\r\n"
                        + "Content-Length: " + content.length + "\r\n"
                        + "Connection: close\r\n\r\n").getBytes(StandardCharsets.UTF_8));
                output.write(content);
                output.flush();
            } catch (Exception error) {
                serverError.set(error);
            }
        });
        serverThread.start();

        FakeStorage storage = new FakeStorage();
        AtomicLong latestProgress = new AtomicLong();
        try {
            String url = "http://127.0.0.1:" + server.getLocalPort() + "/redirect";
            String fileName = new NativeUrlDownloader(storage).download(
                    url,
                    null,
                    (downloaded, total) -> latestProgress.set(downloaded)
            );
            assertEquals("native-video.mp4", fileName);
            assertEquals(fileName, storage.savedPath);
            assertArrayEquals(content, storage.savedBytes);
            assertEquals(content.length, latestProgress.get());
            assertTrue(storage.finished);
            assertFalse(storage.cancelled);
        } finally {
            server.close();
            serverThread.join(3000);
        }
        if (serverError.get() != null) {
            throw serverError.get();
        }
    }

    @Test
    public void rejectsNonHttpUrlsBeforeOpeningStorageWriter() throws Exception {
        FakeStorage storage = new FakeStorage();
        boolean rejected = false;
        try {
            new NativeUrlDownloader(storage).download(
                    "file:///private/file.mp4",
                    null,
                    (downloaded, total) -> {
                    }
            );
        } catch (java.io.IOException expected) {
            rejected = true;
        }
        assertTrue(rejected);
        assertEquals(0, storage.writerStarts);
    }

    private static void readRequest(Socket socket) throws Exception {
        BufferedReader reader = new BufferedReader(new InputStreamReader(
                socket.getInputStream(),
                StandardCharsets.UTF_8
        ));
        while (true) {
            String line = reader.readLine();
            if (line == null || line.isEmpty()) {
                return;
            }
        }
    }

    private static void respond(Socket socket, String response) throws Exception {
        OutputStream output = socket.getOutputStream();
        output.write(response.getBytes(StandardCharsets.UTF_8));
        output.flush();
    }

    private static final class FakeStorage implements NativeFtpServer.Storage {
        private final ByteArrayOutputStream output = new ByteArrayOutputStream();
        int writerStarts;
        String savedPath;
        byte[] savedBytes;
        boolean finished;
        boolean cancelled;

        @Override
        public Map<String, String> getCredentials() {
            return new HashMap<>();
        }

        @Override
        public List<Map<String, Object>> listDirectory(String path) {
            return new ArrayList<>();
        }

        @Override
        public Map<String, Object> stat(String path) {
            return new HashMap<>();
        }

        @Override
        public int startReading(String path, long offset) {
            return 0;
        }

        @Override
        public byte[] readChunk(int readerId, int maxBytes) {
            return null;
        }

        @Override
        public void closeReading(int readerId) {
        }

        @Override
        public int startWriting(String path, boolean append, long offset) {
            writerStarts++;
            savedPath = path;
            return 1;
        }

        @Override
        public void writeChunk(int writerId, byte[] bytes) throws Exception {
            output.write(bytes);
        }

        @Override
        public void finishWriting(int writerId) {
            savedBytes = output.toByteArray();
            finished = true;
        }

        @Override
        public void cancelWriting(int writerId) {
            cancelled = true;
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
