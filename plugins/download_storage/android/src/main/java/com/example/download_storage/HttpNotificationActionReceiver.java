package com.example.download_storage;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public final class HttpNotificationActionReceiver extends BroadcastReceiver {
    static final String ACTION_STOP_HTTP =
            "com.example.ftp_server.STOP_HTTP";
    private static final String PREFERENCES = "download_settings";
    private static final String BACKGROUND_SERVICE_PREFERENCES =
            "id.flutter.background_service";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null || !ACTION_STOP_HTTP.equals(intent.getAction())) {
            return;
        }

        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                .edit()
                .putBoolean("http_enabled", false)
                .putBoolean("receiver_service_running", false)
                .remove("receiver_service_started_at")
                .remove("receiver_service_heartbeat_at")
                .apply();
        context.getSharedPreferences(
                        BACKGROUND_SERVICE_PREFERENCES,
                        Context.MODE_PRIVATE
                )
                .edit()
                .putBoolean("is_manually_stopped", true)
                .apply();

        Intent serviceIntent = new Intent().setClassName(
                context,
                "id.flutter.flutter_background_service.BackgroundService"
        );
        context.stopService(serviceIntent);
    }
}
