package com.example.download_storage;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import org.junit.Test;

public final class FtpControlStorageTest {
    @Test
    public void publishesJobsAndResultsInVirtualControlFolder() throws Exception {
        FakeStorage delegate = new FakeStorage();
        FtpControlStorage storage = new FtpControlStorage(
                Files.createTempDirectory("ftp-control").toFile(),
                delegate,
                () -> "{\"ftpRunning\":true,\"battery\":{\"level\":81}}"
        );

        assertTrue(storage.listDirectory("").stream()
                .anyMatch(item -> ".receiver".equals(item.get("name"))));
        int statusReader = storage.startReading(".receiver/status.json", 0);
        assertEquals(
                "{\"ftpRunning\":true,\"battery\":{\"level\":81}}",
                new String(storage.readChunk(statusReader, 1024), StandardCharsets.UTF_8)
        );
        storage.closeReading(statusReader);

        byte[] job = "{\"id\":\"job_1\",\"url\":\"https://example.test/video.mp4\"}"
                .getBytes(StandardCharsets.UTF_8);
        int writer = storage.startWriting(".receiver/jobs/job_1.json", false, 0);
        storage.writeChunk(writer, job);
        storage.finishWriting(writer);
        assertEquals("job_1", storage.listJobIds().get(0));
        assertEquals(new String(job, StandardCharsets.UTF_8), storage.readJob("job_1"));

        storage.writeJobResult("job_1", "{\"status\":\"completed\"}");
        int resultReader = storage.startReading(".receiver/results/job_1.json", 0);
        assertEquals(
                "{\"status\":\"completed\"}",
                new String(storage.readChunk(resultReader, 1024), StandardCharsets.UTF_8)
        );
        storage.closeReading(resultReader);
        assertNotNull(storage.stat(".receiver/results/job_1.json"));

        storage.delete(".receiver/results/job_1.json");
        assertNull(storage.readJobResult("job_1"));
        storage.delete("regular.txt");
        assertEquals("regular.txt", delegate.deletedPath);
    }

    @Test
    public void rejectsOversizedJobUploads() throws Exception {
        FtpControlStorage storage = new FtpControlStorage(
                Files.createTempDirectory("ftp-control-limit").toFile(),
                new FakeStorage(),
                () -> "{}"
        );
        int writer = storage.startWriting(".receiver/jobs/large.json", false, 0);
        byte[] oversized = new byte[32 * 1024 + 1];
        boolean rejected = false;
        try {
            storage.writeChunk(writer, oversized);
        } catch (java.io.IOException expected) {
            rejected = true;
        } finally {
            storage.cancelWriting(writer);
        }
        assertTrue(rejected);
    }

    private static final class FakeStorage implements NativeFtpServer.Storage {
        String deletedPath;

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
            return 1;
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
            return 2;
        }

        @Override
        public void writeChunk(int writerId, byte[] bytes) {
        }

        @Override
        public void finishWriting(int writerId) {
        }

        @Override
        public void cancelWriting(int writerId) {
        }

        @Override
        public void delete(String path) {
            deletedPath = path;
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
