package com.example.download_storage;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.IBinder;
import android.util.Log;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

public final class NativeFtpService extends Service {
    private static final String TAG = "NativeFtpService";
    private static final String PREFERENCES = "download_settings";
    private static final String FTP_ENABLED_KEY = "ftp_enabled";
    private static final String ACTION_STOP = "com.example.ftp_server.STOP_FTP";
    private static final String CHANNEL_ID = "native_ftp_server";
    private static final int NOTIFICATION_ID = 4211;
    private static volatile boolean serviceCreated;

    private final ExecutorService serviceExecutor = Executors.newSingleThreadExecutor();
    private final AtomicBoolean startRequested = new AtomicBoolean();
    private final AtomicBoolean stopping = new AtomicBoolean();
    private volatile NativeFtpServer ftpServer;
    private DownloadStoragePlugin storage;
    private WifiManager.WifiLock wifiLock;

    static Intent serviceIntent(Context context) {
        return new Intent(context, NativeFtpService.class);
    }

    static void start(Context context) {
        if (!serviceCreated) {
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean("native_ftp_running", false)
                    .putInt("native_ftp_port", 0)
                    .putString("native_ftp_message", "Starting native FTP server...")
                    .apply();
        }
        Intent intent = serviceIntent(context);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            context.startForegroundService(intent);
        } else {
            context.startService(intent);
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        serviceCreated = true;
        createNotificationChannel();
        startForegroundCompat(notification("Starting FTP server..."));
        storage = new DownloadStoragePlugin(getApplicationContext());
        acquireWifiLock();
        writeStatus(false, 0, "Starting native FTP server...");
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            SharedPreferences preferences = getSharedPreferences(PREFERENCES, MODE_PRIVATE);
            preferences.edit()
                    .putBoolean(FTP_ENABLED_KEY, false)
                    .apply();
            recordDiagnostic("ftp_server_stop_requested", "Stopped from the FTP notification.");
            stopSelf(startId);
            return START_NOT_STICKY;
        }

        if (!getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                .getBoolean(FTP_ENABLED_KEY, false)) {
            stopSelf(startId);
            return START_NOT_STICKY;
        }

        if (ftpServer != null && ftpServer.isRunning()) {
            return START_STICKY;
        }
        if (startRequested.compareAndSet(false, true)) {
            serviceExecutor.execute(this::startServer);
        }
        return START_STICKY;
    }

    private void startServer() {
        try {
            if (stopping.get() || (ftpServer != null && ftpServer.isRunning())) {
                return;
            }
            NativeFtpServer server = new NativeFtpServer(
                    storage.nativeFtpStorage(),
                    (running, port, message) -> {
                        writeStatus(running, port, message);
                        updateNotification(message);
                        recordDiagnostic(
                                running
                                        ? "native_ftp_server_started"
                                        : "native_ftp_server_stopped",
                                message
                        );
                    }
            );
            synchronized (this) {
                if (stopping.get()) {
                    return;
                }
                ftpServer = server;
            }
            try {
                server.start();
            } catch (Exception error) {
                String message = error.getMessage() == null
                        ? "Could not start the native FTP server."
                        : error.getMessage();
                writeStatus(false, 0, message);
                updateNotification(message);
                recordDiagnostic("native_ftp_server_start_failed", message);
                Log.e(TAG, "Could not start the native FTP server.", error);
                server.stop();
            }
        } finally {
            startRequested.set(false);
        }
    }

    private void writeStatus(boolean running, int port, String message) {
        getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                .edit()
                .putBoolean("native_ftp_running", running)
                .putInt("native_ftp_port", port)
                .putString("native_ftp_message", message)
                .apply();
    }

    private void recordDiagnostic(String event, String message) {
        DownloadStoragePlugin currentStorage = storage;
        if (currentStorage == null) {
            return;
        }
        serviceExecutor.execute(() -> {
            try {
                currentStorage.recordNativeDiagnostic(event, message);
            } catch (Exception error) {
                Log.e(TAG, "Could not write FTP diagnostic event: " + event, error);
            }
        });
    }

    private void acquireWifiLock() {
        Object service = getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        if (!(service instanceof WifiManager)) {
            recordDiagnostic("native_ftp_wifi_lock_failed", "Wi-Fi service is unavailable.");
            return;
        }
        WifiManager manager = (WifiManager) service;
        int mode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
        try {
            wifiLock = manager.createWifiLock(mode, "ftp_server:native_ftp");
            wifiLock.setReferenceCounted(false);
            wifiLock.acquire();
            recordDiagnostic(
                    "native_ftp_wifi_lock_acquired",
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                            ? "full_low_latency"
                            : "full_high_performance"
            );
        } catch (SecurityException error) {
            wifiLock = null;
            recordDiagnostic("native_ftp_wifi_lock_failed", error.getMessage());
        }
    }

    private void releaseWifiLock() {
        WifiManager.WifiLock lock = wifiLock;
        wifiLock = null;
        if (lock != null && lock.isHeld()) {
            lock.release();
            recordDiagnostic("native_ftp_wifi_lock_released", "FTP service stopped.");
        }
    }

    private void createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return;
        }
        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                "FTP server",
                NotificationManager.IMPORTANCE_LOW
        );
        channel.setDescription("Shows the status of the native FTP server.");
        NotificationManager manager = (NotificationManager) getSystemService(
                Context.NOTIFICATION_SERVICE
        );
        if (manager != null) {
            manager.createNotificationChannel(channel);
        }
    }

    private Notification notification(String content) {
        Intent stopIntent = serviceIntent(this).setAction(ACTION_STOP);
        int pendingIntentFlags = PendingIntent.FLAG_UPDATE_CURRENT;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            pendingIntentFlags |= PendingIntent.FLAG_IMMUTABLE;
        }
        PendingIntent stopPendingIntent = PendingIntent.getService(
                this,
                1,
                stopIntent,
                pendingIntentFlags
        );
        Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        builder
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setContentTitle("FTP server")
                .setContentText(content)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(
                        android.R.drawable.ic_media_pause,
                        "Stop FTP server",
                        stopPendingIntent
                );
        return builder.build();
    }

    private void startForegroundCompat(Notification notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                    NOTIFICATION_ID,
                    notification,
                    android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            );
        } else {
            startForeground(NOTIFICATION_ID, notification);
        }
    }

    private void updateNotification(String content) {
        NotificationManager manager = (NotificationManager) getSystemService(
                Context.NOTIFICATION_SERVICE
        );
        if (manager != null) {
            manager.notify(NOTIFICATION_ID, notification(content));
        }
    }

    @Override
    public void onDestroy() {
        serviceCreated = false;
        NativeFtpServer server;
        synchronized (this) {
            stopping.set(true);
            server = ftpServer;
            ftpServer = null;
        }
        if (server != null) {
            server.stop();
        }
        releaseWifiLock();
        writeStatus(false, 0, "Native FTP service stopped.");
        DownloadStoragePlugin currentStorage = storage;
        storage = null;
        if (currentStorage != null) {
            serviceExecutor.execute(() -> {
                try {
                    currentStorage.closeNativeStorage();
                } catch (Exception error) {
                    Log.e(TAG, "Could not clean up native FTP storage.", error);
                }
            });
        }
        serviceExecutor.shutdown();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
