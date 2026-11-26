package com.example.download_storage;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import android.webkit.MimeTypeMap;

import androidx.annotation.NonNull;

import java.io.File;
import java.io.ByteArrayOutputStream;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.security.SecureRandom;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import org.json.JSONObject;

public final class DownloadStoragePlugin implements
        FlutterPlugin,
        MethodChannel.MethodCallHandler {
    private static final String CHANNEL = "com.example.ftp_server/download_storage";
    private static final String PREFERENCES = "download_settings";
    private static final String TREE_URI_KEY = "directory_tree_uri";
    private static final String FTP_USERNAME_KEY = "ftp_username";
    private static final String FTP_PASSWORD_KEY = "ftp_password";
    private static final String FTP_ENABLED_KEY = "ftp_enabled";
    private static final String HTTP_ENABLED_KEY = "http_enabled";
    private static final String RECEIVER_SERVICE_RUNNING_KEY = "receiver_service_running";
    private static final String RECEIVER_SERVICE_STARTED_AT_KEY = "receiver_service_started_at";
    private static final String RECEIVER_SERVICE_HEARTBEAT_AT_KEY = "receiver_service_heartbeat_at";
    private static final String HTTP_NOTIFICATION_CHANNEL_ID = "http_download_server";
    private static final int HTTP_NOTIFICATION_ID = 112233;
    private static final String DIAGNOSTIC_LOG_FILE = "receiver_diagnostics.log";
    private static final int MAX_DIAGNOSTIC_LOG_BYTES = 512 * 1024;
    private static final Object DIAGNOSTIC_LOG_LOCK = new Object();

    private static final class ActiveWriter {
        final Uri treeUri;
        final String parentDocumentId;
        final Uri partUri;
        final File partFile;
        final File targetFile;
        final String targetPath;
        final String finalName;
        final OutputStream output;

        ActiveWriter(
                Uri treeUri,
                String parentDocumentId,
                Uri partUri,
                File partFile,
                File targetFile,
                String targetPath,
                String finalName,
                OutputStream output
        ) {
            this.treeUri = treeUri;
            this.parentDocumentId = parentDocumentId;
            this.partUri = partUri;
            this.partFile = partFile;
            this.targetFile = targetFile;
            this.targetPath = targetPath;
            this.finalName = finalName;
            this.output = output;
        }
    }

    private static final class ActiveReader {
        final InputStream input;

        ActiveReader(InputStream input) {
            this.input = input;
        }
    }

    @FunctionalInterface
    private interface IoOperation {
        Object run() throws Exception;
    }

    private final ExecutorService ioExecutor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicInteger nextWriterId = new AtomicInteger();
    private final Map<Integer, ActiveWriter> writers = new HashMap<>();
    private final Map<Integer, ActiveReader> readers = new HashMap<>();
    private final Map<String, Integer> activeTargets = new HashMap<>();

    private Context context;
    private MethodChannel channel;

    public DownloadStoragePlugin() {
    }

    DownloadStoragePlugin(Context context) {
        this.context = context.getApplicationContext();
    }

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "hasSelectedFolder":
                runIo(result, () -> selectedTreeUri() != null);
                break;
            case "getDefaultDirectory":
                runIo(result, () -> {
                    java.io.File directory = context.getExternalFilesDir(
                            Environment.DIRECTORY_MOVIES
                    );
                    if (directory == null) {
                        directory = new java.io.File(context.getFilesDir(), "Movies");
                    }
                    return directory.getAbsolutePath();
                });
                break;
            case "getFtpCredentials":
                runIo(result, this::getFtpCredentials);
                break;
            case "isFtpEnabled":
                runIo(result, () -> context.getSharedPreferences(
                        PREFERENCES,
                        Context.MODE_PRIVATE
                ).getBoolean(FTP_ENABLED_KEY, false));
                break;
            case "isHttpEnabled":
                runIo(result, () -> context.getSharedPreferences(
                        PREFERENCES,
                        Context.MODE_PRIVATE
                ).getBoolean(HTTP_ENABLED_KEY, false));
                break;
            case "setHttpEnabled":
                Boolean httpEnabled = call.argument("enabled");
                if (httpEnabled == null) {
                    result.error("invalid_state", "An HTTP enabled state is required.", null);
                } else {
                    runIo(result, () -> {
                        boolean saved = context.getSharedPreferences(
                                PREFERENCES,
                                Context.MODE_PRIVATE
                        ).edit().putBoolean(HTTP_ENABLED_KEY, httpEnabled).commit();
                        if (!saved) {
                            throw new IllegalStateException(
                                    "Could not save the HTTP server state."
                            );
                        }
                        return null;
                    });
                }
                break;
            case "setHttpNotificationInfo":
                String httpTitle = call.argument("title");
                String httpContent = call.argument("content");
                if (httpTitle == null || httpContent == null) {
                    result.error(
                            "invalid_notification",
                            "HTTP notification title and content are required.",
                            null
                    );
                } else {
                    updateHttpNotification(httpTitle, httpContent);
                    result.success(null);
                }
                break;
            case "setFtpEnabled":
                Boolean enabled = call.argument("enabled");
                if (enabled == null) {
                    result.error("invalid_state", "An FTP enabled state is required.", null);
                } else {
                    runIo(result, () -> {
                        boolean saved = context.getSharedPreferences(
                                PREFERENCES,
                                Context.MODE_PRIVATE
                        ).edit().putBoolean(FTP_ENABLED_KEY, enabled).commit();
                        if (!saved) {
                            throw new IllegalStateException(
                                    "Could not save the FTP server state."
                            );
                        }
                        return null;
                    });
                }
                break;
            case "startNativeFtpService":
                try {
                    boolean saved = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                            .edit()
                            .putBoolean(FTP_ENABLED_KEY, true)
                            .commit();
                    if (!saved) {
                        throw new IllegalStateException(
                                "Could not save the FTP server state."
                        );
                    }
                    NativeFtpService.start(context);
                    result.success(null);
                } catch (RuntimeException error) {
                    result.error(
                            "native_ftp_start_failed",
                            error.getMessage() == null
                                    ? "Android could not start the native FTP service."
                                    : error.getMessage(),
                            null
                    );
                }
                break;
            case "stopNativeFtpService":
                context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                        .edit()
                        .putBoolean(FTP_ENABLED_KEY, false)
                        .putBoolean("native_ftp_running", false)
                        .putInt("native_ftp_port", 0)
                        .putString("native_ftp_message", "Native FTP service stopped.")
                        .apply();
                context.stopService(NativeFtpService.serviceIntent(context));
                result.success(null);
                break;
            case "getNativeFtpStatus":
                runIo(result, this::getNativeFtpStatus);
                break;
            case "appendDiagnosticLog":
                String diagnosticEntry = call.argument("entry");
                if (diagnosticEntry == null || diagnosticEntry.isEmpty()) {
                    result.error("invalid_log_entry", "A diagnostic log entry is required.", null);
                } else {
                    runIo(result, () -> {
                        appendDiagnosticLog(diagnosticEntry);
                        return null;
                    });
                }
                break;
            case "getDiagnosticLogs":
                runIo(result, this::getDiagnosticLogs);
                break;
            case "clearDiagnosticLogs":
                runIo(result, () -> {
                    clearDiagnosticLogs();
                    return null;
                });
                break;
            case "getReceiverServiceRunState":
                runIo(result, this::getReceiverServiceRunState);
                break;
            case "setReceiverServiceRunning":
                Boolean receiverServiceRunning = call.argument("running");
                if (receiverServiceRunning == null) {
                    result.error(
                            "invalid_state",
                            "A receiver service state is required.",
                            null
                    );
                } else {
                    runIo(result, () -> {
                        setReceiverServiceRunning(receiverServiceRunning);
                        return null;
                    });
                }
                break;
            case "updateReceiverServiceHeartbeat":
                runIo(result, () -> {
                    updateReceiverServiceHeartbeat();
                    return null;
                });
                break;
            case "getLastProcessExitInfo":
                runIo(result, this::getLastProcessExitInfo);
                break;
            case "getDiagnosticSystemInfo":
                runIo(result, this::getDiagnosticSystemInfo);
                break;
            case "listDirectory":
                String directoryPath = call.argument("path");
                runIo(result, () -> listDirectory(directoryPath));
                break;
            case "stat":
                String statPath = call.argument("path");
                runIo(result, () -> stat(statPath));
                break;
            case "startReading":
                String readPath = call.argument("path");
                Number offset = call.argument("offset");
                runIo(result, () -> startReading(
                        readPath,
                        offset == null ? 0 : offset.longValue()
                ));
                break;
            case "readChunk":
                Integer readerId = call.argument("readerId");
                Number maxBytes = call.argument("maxBytes");
                if (readerId == null) {
                    result.error("invalid_reader", "A reader ID is required.", null);
                } else {
                    runIo(result, () -> readChunk(
                            readerId,
                            maxBytes == null ? 64 * 1024 : maxBytes.intValue()
                    ));
                }
                break;
            case "closeReading":
                Integer closeReaderId = call.argument("readerId");
                if (closeReaderId == null) {
                    result.error("invalid_reader", "A reader ID is required.", null);
                } else {
                    runIo(result, () -> {
                        closeReading(closeReaderId);
                        return null;
                    });
                }
                break;
            case "startWriting":
                String writePath = call.argument("path");
                boolean ftpUpload = writePath != null;
                if (writePath == null) writePath = call.argument("fileName");
                Boolean append = call.argument("append");
                Number resumeOffset = call.argument("offset");
                String finalWritePath = writePath;
                boolean useUniqueTemporaryFile = ftpUpload;
                runIo(result, () -> startWriting(
                        finalWritePath,
                        Boolean.TRUE.equals(append),
                        resumeOffset == null ? 0 : resumeOffset.longValue(),
                        useUniqueTemporaryFile
                ));
                break;
            case "writeChunk":
                Integer writerId = call.argument("writerId");
                byte[] bytes = call.argument("bytes");
                if (writerId == null || bytes == null) {
                    result.error(
                            "invalid_chunk",
                            "A writer ID and byte chunk are required.",
                            null
                    );
                } else {
                    runIo(result, () -> {
                        ActiveWriter writer = writers.get(writerId);
                        if (writer == null) {
                            throw new IOException("The download writer is no longer available.");
                        }
                        writer.output.write(bytes);
                        return null;
                    });
                }
                break;
            case "finishWriting":
                Integer finishWriterId = call.argument("writerId");
                if (finishWriterId == null) {
                    result.error("invalid_writer", "A writer ID is required.", null);
                } else {
                    runIo(result, () -> {
                        finishWriting(finishWriterId);
                        return null;
                    });
                }
                break;
            case "cancelWriting":
                Integer cancelWriterId = call.argument("writerId");
                if (cancelWriterId == null) {
                    result.error("invalid_writer", "A writer ID is required.", null);
                } else {
                    runIo(result, () -> {
                        cancelWriting(cancelWriterId);
                        return null;
                    });
                }
                break;
            case "delete":
                String deletePath = call.argument("path");
                runIo(result, () -> {
                    delete(deletePath);
                    return null;
                });
                break;
            case "makeDirectory":
                String createPath = call.argument("path");
                runIo(result, () -> {
                    makeDirectory(createPath);
                    return null;
                });
                break;
            case "removeDirectory":
                String removePath = call.argument("path");
                runIo(result, () -> {
                    removeDirectory(removePath);
                    return null;
                });
                break;
            case "rename":
                String sourcePath = call.argument("source");
                String destinationPath = call.argument("destination");
                runIo(result, () -> {
                    rename(sourcePath, destinationPath);
                    return null;
                });
                break;
            default:
                result.notImplemented();
        }
    }

    private Map<String, Object> getNativeFtpStatus() {
            android.content.SharedPreferences preferences = context.getSharedPreferences(
                    PREFERENCES,
                    Context.MODE_PRIVATE
            );
            Map<String, Object> status = new HashMap<>();
            status.put("running", preferences.getBoolean("native_ftp_running", false));
            status.put("port", preferences.getInt("native_ftp_port", 0));
            status.put("message", preferences.getString(
                    "native_ftp_message",
                    "Native FTP service is stopped."
            ));
            return status;
        }

    private void updateHttpNotification(String title, String content) {
        createHttpNotificationChannel();
        Intent stopIntent = new Intent(context, HttpNotificationActionReceiver.class)
                .setAction(HttpNotificationActionReceiver.ACTION_STOP_HTTP);
        int pendingIntentFlags = PendingIntent.FLAG_UPDATE_CURRENT;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            pendingIntentFlags |= PendingIntent.FLAG_IMMUTABLE;
        }
        PendingIntent stopPendingIntent = PendingIntent.getBroadcast(
                context,
                2,
                stopIntent,
                pendingIntentFlags
        );
        Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(context, HTTP_NOTIFICATION_CHANNEL_ID)
                : new Notification.Builder(context);
        Notification notification = builder
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentTitle(title)
                .setContentText(content)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(
                        android.R.drawable.ic_media_pause,
                        "Stop HTTP server",
                        stopPendingIntent
                )
                .build();
        NotificationManager manager = (NotificationManager) context.getSystemService(
                Context.NOTIFICATION_SERVICE
        );
        if (manager == null) {
            throw new IllegalStateException("Android notification service is unavailable.");
        }
        manager.notify(HTTP_NOTIFICATION_ID, notification);
    }

    private void createHttpNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return;
        }
        NotificationChannel channel = new NotificationChannel(
                HTTP_NOTIFICATION_CHANNEL_ID,
                "HTTP download server",
                NotificationManager.IMPORTANCE_LOW
        );
        channel.setDescription("Shows the status of the HTTP download server.");
        NotificationManager manager = (NotificationManager) context.getSystemService(
                Context.NOTIFICATION_SERVICE
        );
        if (manager == null) {
            throw new IllegalStateException("Android notification service is unavailable.");
        }
        manager.createNotificationChannel(channel);
    }

    NativeFtpServer.Storage nativeFtpStorage() {
            return new NativeFtpServer.Storage() {
                @Override
                public Map<String, String> getCredentials() throws Exception {
                    return getNativeFtpCredentials();
                }

                @Override
                public List<Map<String, Object>> listDirectory(String path) throws Exception {
                    return listNativeFtpDirectory(path);
                }

                @Override
                public Map<String, Object> stat(String path) throws Exception {
                    return statNativeFtpPath(path);
                }

                @Override
                public int startReading(String path, long offset) throws Exception {
                    return startNativeFtpReading(path, offset);
                }

                @Override
                public byte[] readChunk(int readerId, int maxBytes) throws Exception {
                    return readNativeFtpChunk(readerId, maxBytes);
                }

                @Override
                public void closeReading(int readerId) throws Exception {
                    closeNativeFtpReading(readerId);
                }

                @Override
                public int startWriting(String path, boolean append, long offset) throws Exception {
                    return startNativeFtpWriting(path, append, offset);
                }

                @Override
                public void writeChunk(int writerId, byte[] bytes) throws Exception {
                    writeNativeFtpChunk(writerId, bytes);
                }

                @Override
                public void finishWriting(int writerId) throws Exception {
                    finishNativeFtpWriting(writerId);
                }

                @Override
                public void cancelWriting(int writerId) throws Exception {
                    cancelNativeFtpWriting(writerId);
                }

                @Override
                public void delete(String path) throws Exception {
                    deleteNativeFtpPath(path);
                }

                @Override
                public void makeDirectory(String path) throws Exception {
                    makeNativeFtpDirectory(path);
                }

                @Override
                public void removeDirectory(String path) throws Exception {
                    removeNativeFtpDirectory(path);
                }

                @Override
                public void rename(String source, String destination) throws Exception {
                    renameNativeFtpPath(source, destination);
                }
            };
        }

    private Map<String, String> getNativeFtpCredentials() throws Exception {
            return runNativeStorageIo(this::getFtpCredentials);
        }

    private List<Map<String, Object>> listNativeFtpDirectory(String path) throws Exception {
            return runNativeStorageIo(() -> DownloadStoragePlugin.this.listDirectory(path));
        }

    private Map<String, Object> statNativeFtpPath(String path) throws Exception {
            return runNativeStorageIo(() -> DownloadStoragePlugin.this.stat(path));
        }

    private int startNativeFtpReading(String path, long offset) throws Exception {
            return runNativeStorageIo(() -> DownloadStoragePlugin.this.startReading(path, offset));
        }

    private byte[] readNativeFtpChunk(int readerId, int maxBytes) throws Exception {
            return runNativeStorageIo(() -> DownloadStoragePlugin.this.readChunk(readerId, maxBytes));
        }

    private void closeNativeFtpReading(int readerId) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.closeReading(readerId);
                return null;
            });
        }

    private int startNativeFtpWriting(String path, boolean append, long offset) throws Exception {
            return runNativeStorageIo(() -> DownloadStoragePlugin.this.startWriting(
                    path,
                    append,
                    offset,
                    true
            ));
        }

    private void writeNativeFtpChunk(int writerId, byte[] bytes) throws Exception {
            runNativeStorageIo(() -> {
                ActiveWriter writer = writers.get(writerId);
                if (writer == null) {
                    throw new IOException("The FTP writer is no longer available.");
                }
                writer.output.write(bytes);
                return null;
            });
        }

    private void finishNativeFtpWriting(int writerId) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.finishWriting(writerId);
                return null;
            });
        }

    private void cancelNativeFtpWriting(int writerId) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.cancelWriting(writerId);
                return null;
            });
        }

    private void deleteNativeFtpPath(String path) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.delete(path);
                return null;
            });
        }

    private void makeNativeFtpDirectory(String path) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.makeDirectory(path);
                return null;
            });
        }

    private void removeNativeFtpDirectory(String path) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.removeDirectory(path);
                return null;
            });
        }

    private void renameNativeFtpPath(String source, String destination) throws Exception {
            runNativeStorageIo(() -> {
                DownloadStoragePlugin.this.rename(source, destination);
                return null;
            });
        }

    void recordNativeDiagnostic(String event, String message) throws Exception {
            runNativeStorageIo(() -> {
                java.text.SimpleDateFormat timestamp = new java.text.SimpleDateFormat(
                        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
                        Locale.ROOT
                );
                timestamp.setTimeZone(java.util.TimeZone.getTimeZone("UTC"));
                String entry = new JSONObject()
                        .put("timestamp", timestamp.format(new java.util.Date()))
                        .put("event", event)
                        .put("message", message)
                        .toString();
                appendDiagnosticLog(entry);
                return null;
            });
        }

    void closeNativeStorage() throws Exception {
            try {
                runNativeStorageIo(() -> {
                    for (ActiveWriter writer : writers.values()) {
                        try {
                            writer.output.close();
                            if (writer.treeUri == null) {
                                writer.partFile.delete();
                            } else {
                                DocumentsContract.deleteDocument(
                                        context.getContentResolver(),
                                        writer.partUri
                                );
                            }
                        } catch (Exception ignored) {
                        }
                    }
                    for (ActiveReader reader : readers.values()) {
                        try {
                            reader.input.close();
                        } catch (IOException ignored) {
                        }
                    }
                    writers.clear();
                    readers.clear();
                    activeTargets.clear();
                    return null;
                });
            } finally {
                ioExecutor.shutdown();
            }
        }

    private <T> T runNativeStorageIo(Callable<T> operation) throws Exception {
            Future<T> future = ioExecutor.submit(operation);
            try {
                return future.get();
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Native FTP storage operation was interrupted.", error);
            } catch (ExecutionException error) {
                Throwable cause = error.getCause();
                if (cause instanceof Exception) {
                    throw (Exception) cause;
                }
                throw new IOException("Native FTP storage operation failed.", cause);
            }
        }
    private void appendDiagnosticLog(String entry) throws IOException {
        byte[] bytes = (entry.replace('\r', ' ').replace('\n', ' ') + "\n")
                .getBytes(StandardCharsets.UTF_8);
        if (bytes.length > MAX_DIAGNOSTIC_LOG_BYTES) {
            throw new IOException("Diagnostic log entry is too large.");
        }
        synchronized (DIAGNOSTIC_LOG_LOCK) {
            File file = new File(context.getFilesDir(), DIAGNOSTIC_LOG_FILE);
            if (file.length() + bytes.length > MAX_DIAGNOSTIC_LOG_BYTES) {
                try (FileOutputStream output = new FileOutputStream(file, false)) {
                    output.write(
                            "{\"event\":\"log_rotated\",\"message\":\"Older entries were removed.\"}\n"
                                    .getBytes(StandardCharsets.UTF_8)
                    );
                }
            }
            try (FileOutputStream output = new FileOutputStream(file, true)) {
                output.write(bytes);
                output.getFD().sync();
            }
        }
    }

    private String getDiagnosticLogs() throws IOException {
        synchronized (DIAGNOSTIC_LOG_LOCK) {
            File file = new File(context.getFilesDir(), DIAGNOSTIC_LOG_FILE);
            if (!file.exists()) {
                return "";
            }
            try (FileInputStream input = new FileInputStream(file);
                 ByteArrayOutputStream output = new ByteArrayOutputStream()) {
                byte[] buffer = new byte[8192];
                int count;
                while ((count = input.read(buffer)) != -1) {
                    output.write(buffer, 0, count);
                }
                return output.toString(StandardCharsets.UTF_8.name());
            }
        }
    }

    private void clearDiagnosticLogs() throws IOException {
        synchronized (DIAGNOSTIC_LOG_LOCK) {
            try (FileOutputStream output = new FileOutputStream(
                    new File(context.getFilesDir(), DIAGNOSTIC_LOG_FILE),
                    false
            )) {
                output.getFD().sync();
            }
        }
    }

    private Map<String, Object> getReceiverServiceRunState() {
        android.content.SharedPreferences preferences = context.getSharedPreferences(
                PREFERENCES,
                Context.MODE_PRIVATE
        );
        Map<String, Object> state = new HashMap<>();
        state.put(
                "running",
                preferences.getBoolean(RECEIVER_SERVICE_RUNNING_KEY, false)
        );
        state.put(
                "startedAtMs",
                preferences.getLong(RECEIVER_SERVICE_STARTED_AT_KEY, 0L)
        );
        state.put(
                "heartbeatAtMs",
                preferences.getLong(RECEIVER_SERVICE_HEARTBEAT_AT_KEY, 0L)
        );
        return state;
    }

    private void setReceiverServiceRunning(boolean running) throws IOException {
        android.content.SharedPreferences.Editor editor = context.getSharedPreferences(
                PREFERENCES,
                Context.MODE_PRIVATE
        ).edit().putBoolean(RECEIVER_SERVICE_RUNNING_KEY, running);
        if (running) {
            long now = System.currentTimeMillis();
            editor.putLong(RECEIVER_SERVICE_STARTED_AT_KEY, now);
            editor.putLong(RECEIVER_SERVICE_HEARTBEAT_AT_KEY, now);
        } else {
            editor.remove(RECEIVER_SERVICE_STARTED_AT_KEY);
            editor.remove(RECEIVER_SERVICE_HEARTBEAT_AT_KEY);
        }
        if (!editor.commit()) {
            throw new IOException("Could not save the receiver service marker.");
        }
    }

    private void updateReceiverServiceHeartbeat() throws IOException {
        android.content.SharedPreferences preferences = context.getSharedPreferences(
                PREFERENCES,
                Context.MODE_PRIVATE
        );
        if (preferences.getBoolean(RECEIVER_SERVICE_RUNNING_KEY, false)
                && !preferences.edit()
                        .putLong(
                                RECEIVER_SERVICE_HEARTBEAT_AT_KEY,
                                System.currentTimeMillis()
                        )
                        .commit()) {
            throw new IOException("Could not save the receiver service heartbeat.");
        }
    }

    private Map<String, Object> getLastProcessExitInfo() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return null;
        }
        ActivityManager activityManager = (ActivityManager) context.getSystemService(
                Context.ACTIVITY_SERVICE
        );
        if (activityManager == null) {
            return null;
        }
        List<ApplicationExitInfo> exitInfos = activityManager.getHistoricalProcessExitReasons(
                context.getPackageName(),
                0,
                1
        );
        if (exitInfos == null || exitInfos.isEmpty()) {
            return null;
        }
        ApplicationExitInfo exitInfo = exitInfos.get(0);
        Map<String, Object> details = new HashMap<>();
        details.put("timestampMs", exitInfo.getTimestamp());
        details.put("reason", processExitReasonName(exitInfo.getReason()));
        details.put("description", exitInfo.getDescription());
        details.put("processName", exitInfo.getProcessName());
        details.put("importance", exitInfo.getImportance());
        details.put("status", exitInfo.getStatus());
        details.put("pssKb", exitInfo.getPss());
        details.put("rssKb", exitInfo.getRss());
        return details;
    }

    private Map<String, Object> getDiagnosticSystemInfo() {
        Map<String, Object> details = new HashMap<>();
        details.put("platform", "Android");
        details.put("androidRelease", Build.VERSION.RELEASE);
        details.put("sdkInt", Build.VERSION.SDK_INT);
        details.put("manufacturer", Build.MANUFACTURER);
        details.put("model", Build.MODEL);
        return details;
    }

    private String processExitReasonName(int reason) {
        switch (reason) {
            case ApplicationExitInfo.REASON_EXIT_SELF:
                return "exit_self";
            case ApplicationExitInfo.REASON_SIGNALED:
                return "signaled";
            case ApplicationExitInfo.REASON_LOW_MEMORY:
                return "low_memory";
            case ApplicationExitInfo.REASON_CRASH:
                return "crash";
            case ApplicationExitInfo.REASON_CRASH_NATIVE:
                return "native_crash";
            case ApplicationExitInfo.REASON_ANR:
                return "anr";
            case ApplicationExitInfo.REASON_INITIALIZATION_FAILURE:
                return "initialization_failure";
            case ApplicationExitInfo.REASON_PERMISSION_CHANGE:
                return "permission_change";
            case ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE:
                return "excessive_resource_usage";
            case ApplicationExitInfo.REASON_USER_REQUESTED:
                return "user_requested";
            case ApplicationExitInfo.REASON_USER_STOPPED:
                return "user_stopped";
            case ApplicationExitInfo.REASON_DEPENDENCY_DIED:
                return "dependency_died";
            case ApplicationExitInfo.REASON_OTHER:
                return "other";
            default:
                return "unknown_" + reason;
        }
    }

    private void runIo(MethodChannel.Result result, IoOperation operation) {
        ioExecutor.execute(() -> {
            try {
                Object value = operation.run();
                mainHandler.post(() -> result.success(value));
            } catch (Exception error) {
                mainHandler.post(() -> result.error(
                        "download_storage_error",
                        error.getMessage() == null
                                ? "Could not write to the selected folder."
                                : error.getMessage(),
                        null
                ));
            }
        });
    }

    private Uri selectedTreeUri() {
        String value = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                .getString(TREE_URI_KEY, null);
        return value == null ? null : Uri.parse(value);
    }

    private Map<String, String> getFtpCredentials() throws IOException {
        android.content.SharedPreferences preferences = context.getSharedPreferences(
                PREFERENCES,
                Context.MODE_PRIVATE
        );
        String username = preferences.getString(FTP_USERNAME_KEY, "ftp");
        String password = preferences.getString(FTP_PASSWORD_KEY, null);
        if (password == null || password.length() != 6) {
            String letters = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
            String numbers = "23456789";
            String symbols = "!@#$%&*+-_";
            String alphabet = letters + numbers + symbols;
            SecureRandom random = new SecureRandom();
            char[] generated = new char[6];
            generated[0] = letters.charAt(random.nextInt(letters.length()));
            generated[1] = numbers.charAt(random.nextInt(numbers.length()));
            generated[2] = symbols.charAt(random.nextInt(symbols.length()));
            for (int i = 3; i < generated.length; i++) {
                generated[i] = alphabet.charAt(random.nextInt(alphabet.length()));
            }
            for (int i = generated.length - 1; i > 0; i--) {
                int swapIndex = random.nextInt(i + 1);
                char value = generated[i];
                generated[i] = generated[swapIndex];
                generated[swapIndex] = value;
            }
            password = new String(generated);
            if (!preferences.edit()
                    .putString(FTP_USERNAME_KEY, username)
                    .putString(FTP_PASSWORD_KEY, password)
                    .commit()) {
                throw new IOException("Could not save FTP credentials.");
            }
        }
        Map<String, String> result = new HashMap<>();
        result.put("username", username);
        result.put("password", password);
        return result;
    }

    private String normalizePath(String path) throws IOException {
        if (path == null || path.indexOf('\0') >= 0 || path.indexOf('\\') >= 0) {
            throw new IOException("Invalid FTP path.");
        }
        Deque<String> segments = new ArrayDeque<>();
        for (String segment : path.split("/")) {
            if (segment.isEmpty() || segment.equals(".")) {
                continue;
            }
            if (segment.equals("..")) {
                if (!segments.isEmpty()) {
                    segments.removeLast();
                }
                continue;
            }
            if (segment.length() > 255) {
                throw new IOException("FTP path component is too long.");
            }
            segments.addLast(segment);
        }
        return String.join("/", segments);
    }

    private File fallbackRoot() throws IOException {
        File directory = context.getExternalFilesDir(Environment.DIRECTORY_MOVIES);
        if (directory == null) {
            directory = new File(context.getFilesDir(), "Movies");
        }
        File root = directory.getCanonicalFile();
        if (!root.exists() && !root.mkdirs()) {
            throw new IOException("Could not create the download folder.");
        }
        return root;
    }

    private File fallbackFile(String path) throws Exception {
        String normalized = normalizePath(path);
        File root = fallbackRoot();
        File target = new File(root, normalized).getCanonicalFile();
        if (!target.equals(root) && !target.getPath().startsWith(root.getPath() + File.separator)) {
            throw new IOException("FTP path is outside the download folder.");
        }
        return target;
    }

    private String resolveDocumentId(Uri treeUri, String path) throws Exception {
        String documentId = DocumentsContract.getTreeDocumentId(treeUri);
        String normalized = normalizePath(path);
        if (normalized.isEmpty()) {
            return documentId;
        }
        String[] segments = normalized.split("/");
        for (int i = 0; i < segments.length; i++) {
            Uri child = findChild(treeUri, documentId, segments[i]);
            if (child == null) {
                throw new IOException("FTP path does not exist.");
            }
            if (i < segments.length - 1 && !isDirectory(child)) {
                throw new IOException("An FTP path component is not a folder.");
            }
            documentId = DocumentsContract.getDocumentId(child);
        }
        return documentId;
    }

    private Uri documentUri(Uri treeUri, String path) throws Exception {
        return DocumentsContract.buildDocumentUriUsingTree(
                treeUri,
                resolveDocumentId(treeUri, path)
        );
    }

    private boolean isDirectory(Uri documentUri) throws Exception {
        String[] projection = {DocumentsContract.Document.COLUMN_MIME_TYPE};
        try (Cursor cursor = context.getContentResolver().query(
                documentUri,
                projection,
                null,
                null,
                null
        )) {
            if (cursor == null || !cursor.moveToFirst()) {
                throw new IOException("Could not read the selected FTP item.");
            }
            return DocumentsContract.Document.MIME_TYPE_DIR.equals(
                    cursor.getString(0)
            );
        }
    }

    private Map<String, Object> metadata(
            String name,
            String mimeType,
            long size,
            long modified
    ) {
        Map<String, Object> item = new HashMap<>();
        item.put("name", name);
        item.put("isDirectory", DocumentsContract.Document.MIME_TYPE_DIR.equals(mimeType));
        item.put("size", Math.max(0, size));
        item.put("lastModified", Math.max(0, modified));
        return item;
    }

    private List<Map<String, Object>> listDirectory(String path) throws Exception {
        Uri treeUri = selectedTreeUri();
        List<Map<String, Object>> items = new ArrayList<>();
        if (treeUri == null) {
            File directory = fallbackFile(path);
            if (!directory.isDirectory()) {
                throw new IOException("FTP path is not a folder.");
            }
            File[] files = directory.listFiles();
            if (files == null) {
                throw new IOException("Could not list the FTP folder.");
            }
            for (File file : files) {
                items.add(metadata(
                        file.getName(),
                        file.isDirectory()
                                ? DocumentsContract.Document.MIME_TYPE_DIR
                                : "application/octet-stream",
                        file.isFile() ? file.length() : 0,
                        file.lastModified()
                ));
            }
            return items;
        }

        String parentDocumentId = resolveDocumentId(treeUri, path);
        Uri childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                treeUri,
                parentDocumentId
        );
        String[] projection = {
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED
        };
        try (Cursor cursor = context.getContentResolver().query(
                childrenUri,
                projection,
                null,
                null,
                null
        )) {
            if (cursor == null) {
                throw new IOException("Could not list the selected FTP folder.");
            }
            int nameColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
            );
            int mimeColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_MIME_TYPE
            );
            int sizeColumn = cursor.getColumnIndex(
                    DocumentsContract.Document.COLUMN_SIZE
            );
            int modifiedColumn = cursor.getColumnIndex(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED
            );
            while (cursor.moveToNext()) {
                items.add(metadata(
                        cursor.getString(nameColumn),
                        cursor.getString(mimeColumn),
                        sizeColumn < 0 || cursor.isNull(sizeColumn)
                                ? 0
                                : cursor.getLong(sizeColumn),
                        modifiedColumn < 0 || cursor.isNull(modifiedColumn)
                                ? 0
                                : cursor.getLong(modifiedColumn)
                ));
            }
        }
        return items;
    }

    private Map<String, Object> stat(String path) throws Exception {
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            File file = fallbackFile(path);
            if (!file.exists()) {
                throw new IOException("FTP path does not exist.");
            }
            return metadata(
                    file.getName(),
                    file.isDirectory()
                            ? DocumentsContract.Document.MIME_TYPE_DIR
                            : "application/octet-stream",
                    file.isFile() ? file.length() : 0,
                    file.lastModified()
            );
        }

        Uri uri = documentUri(treeUri, path);
        String[] projection = {
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED
        };
        try (Cursor cursor = context.getContentResolver().query(
                uri,
                projection,
                null,
                null,
                null
        )) {
            if (cursor == null || !cursor.moveToFirst()) {
                throw new IOException("Could not read FTP item details.");
            }
            return metadata(
                    cursor.getString(0),
                    cursor.getString(1),
                    cursor.isNull(2) ? 0 : cursor.getLong(2),
                    cursor.isNull(3) ? 0 : cursor.getLong(3)
            );
        }
    }

    private int startReading(String path, long offset) throws Exception {
        if (offset < 0) {
            throw new IOException("Invalid FTP restart offset.");
        }
        String normalized = normalizePath(path);
        if (normalized.isEmpty()) {
            throw new IOException("The FTP root is a folder.");
        }
        Uri treeUri = selectedTreeUri();
        InputStream input;
        if (treeUri == null) {
            File file = fallbackFile(normalized);
            if (!file.isFile()) {
                throw new IOException("FTP file does not exist.");
            }
            input = new FileInputStream(file);
        } else {
            Uri uri = documentUri(treeUri, normalized);
            if (isDirectory(uri)) {
                throw new IOException("FTP item is a folder, not a file.");
            }
            input = context.getContentResolver().openInputStream(uri);
            if (input == null) {
                throw new IOException("Could not open the FTP file.");
            }
        }
        try {
            skipFully(input, offset);
        } catch (Exception error) {
            input.close();
            throw error;
        }
        int id = nextWriterId.incrementAndGet();
        readers.put(id, new ActiveReader(input));
        return id;
    }

    private void skipFully(InputStream input, long bytes) throws IOException {
        long remaining = bytes;
        while (remaining > 0) {
            long skipped = input.skip(remaining);
            if (skipped == 0) {
                if (input.read() < 0) {
                    throw new IOException("FTP restart offset exceeds file size.");
                }
                skipped = 1;
            }
            remaining -= skipped;
        }
    }

    private byte[] readChunk(int readerId, int maxBytes) throws Exception {
        ActiveReader reader = readers.get(readerId);
        if (reader == null) {
            throw new IOException("The FTP reader is no longer available.");
        }
        int size = Math.max(1, Math.min(maxBytes, 256 * 1024));
        byte[] buffer = new byte[size];
        int count = reader.input.read(buffer);
        if (count < 0) {
            closeReading(readerId);
            return null;
        }
        return count == buffer.length ? buffer : java.util.Arrays.copyOf(buffer, count);
    }

    private void closeReading(int readerId) throws IOException {
        ActiveReader reader = readers.remove(readerId);
        if (reader != null) {
            reader.input.close();
        }
    }

    private int startWriting(
            String path,
            boolean append,
            long resumeOffset,
            boolean useUniqueTemporaryFile
    ) throws Exception {
        String normalized = normalizePath(path);
        if (normalized.isEmpty() || normalized.endsWith("/")) {
            throw new IOException("An FTP file name is required.");
        }
        if (resumeOffset < 0) {
            throw new IOException("Invalid FTP restart offset.");
        }
        if (activeTargets.containsKey(normalized)) {
            throw new IOException("This FTP file is already being written.");
        }

        int separator = normalized.lastIndexOf('/');
        String parentPath = separator < 0 ? "" : normalized.substring(0, separator);
        String fileName = separator < 0 ? normalized : normalized.substring(separator + 1);
        if (fileName.isEmpty() || fileName.equals(".") || fileName.equals("..")) {
            throw new IOException("Invalid FTP file name.");
        }

        Uri treeUri = selectedTreeUri();
        Uri partUri = null;
        File partFile = null;
        File targetFile = null;
        String parentDocumentId = null;
        OutputStream output = null;
        activeTargets.put(normalized, -1);
        try {
            if (treeUri == null) {
                File parent = fallbackFile(parentPath);
                if (!parent.isDirectory()) {
                    throw new IOException("The FTP parent folder does not exist.");
                }
                targetFile = fallbackFile(normalized);
                if (targetFile.isDirectory()) {
                    throw new IOException("The FTP target is a folder.");
                }
                if (useUniqueTemporaryFile) {
                    partFile = File.createTempFile(".ftp-upload-", ".part", parent);
                } else {
                    partFile = fallbackFile(normalized + ".part");
                    if (partFile.exists() && !partFile.delete()) {
                        throw new IOException("Could not remove an incomplete download.");
                    }
                }
                output = new FileOutputStream(partFile, false);
                if (append || resumeOffset > 0) {
                    copyExisting(targetFile, output, append ? Long.MAX_VALUE : resumeOffset);
                }
            } else {
                parentDocumentId = resolveDocumentId(treeUri, parentPath);
                Uri parentUri = DocumentsContract.buildDocumentUriUsingTree(
                        treeUri,
                        parentDocumentId
                );
                Uri oldTarget = findChild(treeUri, parentDocumentId, fileName);
                if (oldTarget != null && isDirectory(oldTarget)) {
                    throw new IOException("The FTP target is a folder.");
                }
                String partName;
                if (useUniqueTemporaryFile) {
                    partName = ".ftp-upload-" + UUID.randomUUID();
                } else {
                    partName = fileName + ".part";
                    Uri oldPart = findChild(treeUri, parentDocumentId, partName);
                    if (oldPart != null &&
                            !DocumentsContract.deleteDocument(
                                    context.getContentResolver(),
                                    oldPart
                            )) {
                        throw new IOException("Could not remove an incomplete download.");
                    }
                }
                String extension = extension(fileName);
                String mimeType = MimeTypeMap.getSingleton()
                        .getMimeTypeFromExtension(extension.toLowerCase(Locale.ROOT));
                if (mimeType == null) {
                    mimeType = "application/octet-stream";
                }
                partUri = DocumentsContract.createDocument(
                        context.getContentResolver(),
                        parentUri,
                        mimeType,
                        partName
                );
                if (partUri == null) {
                    throw new IOException("Could not create the FTP upload file.");
                }
                output = context.getContentResolver().openOutputStream(partUri, "w");
                if (output == null) {
                    DocumentsContract.deleteDocument(context.getContentResolver(), partUri);
                    throw new IOException("Could not open the FTP upload file.");
                }
                if (append || resumeOffset > 0) {
                    if (oldTarget == null) {
                        if (resumeOffset > 0) {
                            throw new IOException("FTP restart target does not exist.");
                        }
                    } else {
                        InputStream existing = context.getContentResolver().openInputStream(oldTarget);
                        if (existing == null) {
                            throw new IOException("Could not read the existing FTP file.");
                        }
                        try (InputStream source = existing) {
                            copyExisting(
                                    source,
                                    output,
                                    append ? Long.MAX_VALUE : resumeOffset
                            );
                        }
                    }
                }
            }

            int id = nextWriterId.incrementAndGet();
            writers.put(id, new ActiveWriter(
                    treeUri,
                    parentDocumentId,
                    partUri,
                    partFile,
                    targetFile,
                    normalized,
                    fileName,
                    output
            ));
            activeTargets.put(normalized, id);
            return id;
        } catch (Exception error) {
            activeTargets.remove(normalized);
            if (output != null) {
                try {
                    output.close();
                } catch (IOException ignored) {
                }
            }
            if (partUri != null) {
                DocumentsContract.deleteDocument(context.getContentResolver(), partUri);
            }
            if (partFile != null) {
                partFile.delete();
            }
            throw error;
        }
    }

    private void copyExisting(File source, OutputStream output, long bytes) throws Exception {
        if (!source.exists()) {
            if (bytes > 0 && bytes != Long.MAX_VALUE) {
                throw new IOException("FTP restart target does not exist.");
            }
            return;
        }
        if (!source.isFile()) {
            throw new IOException("The FTP target is not a file.");
        }
        try (InputStream input = new FileInputStream(source)) {
            copyExisting(input, output, bytes);
        }
    }

    private void copyExisting(InputStream input, OutputStream output, long bytes) throws Exception {
        byte[] buffer = new byte[64 * 1024];
        long remaining = bytes;
        while (remaining > 0) {
            int count = input.read(buffer, 0, (int) Math.min(buffer.length, remaining));
            if (count < 0) {
                if (bytes != Long.MAX_VALUE) {
                    throw new IOException("FTP restart offset exceeds file size.");
                }
                break;
            }
            output.write(buffer, 0, count);
            if (bytes != Long.MAX_VALUE) {
                remaining -= count;
            }
        }
    }

    private String extension(String name) {
        int dot = name.lastIndexOf('.');
        return dot < 0 ? "" : name.substring(dot + 1);
    }

    private void finishWriting(int writerId) throws Exception {
        ActiveWriter writer = writers.get(writerId);
        if (writer == null) {
            throw new IOException("The download writer is no longer available.");
        }

        writer.output.flush();
        writer.output.close();

        if (writer.treeUri == null) {
            if (writer.targetFile.exists() && !writer.targetFile.delete()) {
                throw new IOException("Could not replace the existing downloaded file.");
            }
            if (!writer.partFile.renameTo(writer.targetFile)) {
                throw new IOException("Could not finalize the downloaded file.");
            }
        } else {
            Uri oldFinal = findChild(
                    writer.treeUri,
                    writer.parentDocumentId,
                    writer.finalName
            );
            if (oldFinal != null &&
                    !DocumentsContract.deleteDocument(context.getContentResolver(), oldFinal)) {
                throw new IOException("Could not replace the existing downloaded file.");
            }
            Uri finalUri = DocumentsContract.renameDocument(
                    context.getContentResolver(),
                    writer.partUri,
                    writer.finalName
            );
            if (finalUri == null) {
                throw new IOException("Could not finalize the downloaded file.");
            }
        }
        writers.remove(writerId);
        activeTargets.remove(writer.targetPath);
    }

    private void cancelWriting(int writerId) throws Exception {
        ActiveWriter writer = writers.remove(writerId);
        if (writer == null) {
            return;
        }
        try {
            writer.output.close();
        } finally {
            if (writer.treeUri == null) {
                writer.partFile.delete();
            } else {
                DocumentsContract.deleteDocument(context.getContentResolver(), writer.partUri);
            }
            activeTargets.remove(writer.targetPath);
        }
    }

    private void delete(String path) throws Exception {
        String normalized = normalizePath(path);
        if (normalized.isEmpty()) {
            throw new IOException("The FTP root cannot be deleted.");
        }
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            File file = fallbackFile(normalized);
            if (!file.exists() || file.isDirectory()) {
                throw new IOException("FTP file does not exist or is a folder.");
            }
            if (!file.delete()) {
                throw new IOException("Could not delete the FTP file.");
            }
            return;
        }
        Uri uri = documentUri(treeUri, normalized);
        if (isDirectory(uri)) {
            throw new IOException("Use RMD to delete an FTP folder.");
        }
        if (!DocumentsContract.deleteDocument(context.getContentResolver(), uri)) {
            throw new IOException("Could not delete the FTP file.");
        }
    }

    private void makeDirectory(String path) throws Exception {
        String normalized = normalizePath(path);
        if (normalized.isEmpty()) {
            throw new IOException("The FTP root already exists.");
        }
        int separator = normalized.lastIndexOf('/');
        String parentPath = separator < 0 ? "" : normalized.substring(0, separator);
        String name = separator < 0 ? normalized : normalized.substring(separator + 1);
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            File parent = fallbackFile(parentPath);
            File directory = fallbackFile(normalized);
            if (!parent.isDirectory() || !directory.mkdir()) {
                throw new IOException("Could not create the FTP folder.");
            }
            return;
        }
        String parentId = resolveDocumentId(treeUri, parentPath);
        if (findChild(treeUri, parentId, name) != null) {
            throw new IOException("An FTP item with that name already exists.");
        }
        Uri parent = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId);
        if (DocumentsContract.createDocument(
                context.getContentResolver(),
                parent,
                DocumentsContract.Document.MIME_TYPE_DIR,
                name
        ) == null) {
            throw new IOException("Could not create the FTP folder.");
        }
    }

    private void removeDirectory(String path) throws Exception {
        String normalized = normalizePath(path);
        if (normalized.isEmpty()) {
            throw new IOException("The FTP root cannot be deleted.");
        }
        List<Map<String, Object>> contents = listDirectory(normalized);
        if (!contents.isEmpty()) {
            throw new IOException("The FTP folder is not empty.");
        }
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            File directory = fallbackFile(normalized);
            if (!directory.isDirectory() || !directory.delete()) {
                throw new IOException("Could not delete the FTP folder.");
            }
            return;
        }
        Uri uri = documentUri(treeUri, normalized);
        if (!isDirectory(uri) ||
                !DocumentsContract.deleteDocument(context.getContentResolver(), uri)) {
            throw new IOException("Could not delete the FTP folder.");
        }
    }

    private void rename(String source, String destination) throws Exception {
        String from = normalizePath(source);
        String to = normalizePath(destination);
        if (from.isEmpty() || to.isEmpty()) {
            throw new IOException("The FTP root cannot be renamed.");
        }
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            File fromFile = fallbackFile(from);
            File toFile = fallbackFile(to);
            if (!fromFile.exists() || toFile.exists() || !fromFile.renameTo(toFile)) {
                throw new IOException("Could not rename the FTP item.");
            }
            return;
        }

        Uri fromUri = documentUri(treeUri, from);
        boolean movingDirectory = isDirectory(fromUri);
        if (movingDirectory && to.startsWith(from + "/")) {
            throw new IOException("A folder cannot be moved inside itself.");
        }
        int sourceSeparator = from.lastIndexOf('/');
        String sourceParentPath = sourceSeparator < 0 ? "" : from.substring(0, sourceSeparator);
        int destinationSeparator = to.lastIndexOf('/');
        String destinationParentPath = destinationSeparator < 0
                ? ""
                : to.substring(0, destinationSeparator);
        String destinationName = destinationSeparator < 0
                ? to
                : to.substring(destinationSeparator + 1);
        String sourceParentId = resolveDocumentId(treeUri, sourceParentPath);
        String destinationParentId = resolveDocumentId(treeUri, destinationParentPath);
        if (findChild(treeUri, destinationParentId, destinationName) != null) {
            throw new IOException("An FTP item with that name already exists.");
        }

        Uri movedUri;
        if (sourceParentId.equals(destinationParentId)) {
            movedUri = DocumentsContract.renameDocument(
                    context.getContentResolver(),
                    fromUri,
                    destinationName
            );
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            Uri sourceParent = DocumentsContract.buildDocumentUriUsingTree(
                    treeUri,
                    sourceParentId
            );
            Uri destinationParent = DocumentsContract.buildDocumentUriUsingTree(
                    treeUri,
                    destinationParentId
            );
            movedUri = DocumentsContract.moveDocument(
                    context.getContentResolver(),
                    fromUri,
                    sourceParent,
                    destinationParent
            );
            if (movedUri != null) {
                movedUri = DocumentsContract.renameDocument(
                        context.getContentResolver(),
                        movedUri,
                        destinationName
                );
            }
        } else {
            throw new IOException("Moving FTP items between folders is not supported.");
        }
        if (movedUri == null) {
            throw new IOException("Could not rename the FTP item.");
        }
    }

    private Uri findChild(Uri treeUri, String parentDocumentId, String name) throws Exception {
        Uri childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                treeUri,
                parentDocumentId
        );
        String[] projection = {
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
        };
        try (Cursor cursor = context.getContentResolver().query(
                childrenUri,
                projection,
                null,
                null,
                null
        )) {
            if (cursor == null) {
                throw new IOException("Could not inspect the selected FTP folder.");
            }
            int idColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID
            );
            int nameColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
            );
            while (cursor.moveToNext()) {
                if (name.equals(cursor.getString(nameColumn))) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                            treeUri,
                            cursor.getString(idColumn)
                    );
                }
            }
        }
        return null;
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        ioExecutor.execute(() -> {
            for (ActiveWriter writer : writers.values()) {
                try {
                    writer.output.close();
                    if (writer.treeUri == null) {
                        writer.partFile.delete();
                    } else {
                        DocumentsContract.deleteDocument(
                                context.getContentResolver(),
                                writer.partUri
                        );
                    }
                } catch (Exception ignored) {
                }
            }
            for (ActiveReader reader : readers.values()) {
                try {
                    reader.input.close();
                } catch (IOException ignored) {
                }
            }
            writers.clear();
            readers.clear();
            activeTargets.clear();
            ioExecutor.shutdown();
        });
    }
}
