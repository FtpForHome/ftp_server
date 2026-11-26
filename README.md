# ftp_server

A new Flutter project.

## Dart FTP protocol soak test

The opt-in test exercises the Dart FTP implementation with authenticated
`NOOP` heartbeats and reconnects every ten minutes. It is a protocol regression
test only; the Android app now runs FTP from a native foreground service, so this
test does not exercise the production Android FTP server or Android lifecycle.

In PowerShell, run it for one hour:

```powershell
$env:FTP_SOAK_DURATION = '1h'
flutter test test/ftp_server_soak_test.dart
Remove-Item Env:FTP_SOAK_DURATION
```

Use `'1d'` instead of `'1h'` for a 24-hour soak. The test is skipped by default
so regular test runs do not block for hours.

## Independent Android servers

On Android, the native FTP service owns the FTP sockets and has its own ongoing
notification and Stop FTP Server action. The HTTP download listener runs as a
separate foreground service with an HTTP-only notification and Stop HTTP Server
action. Each server can be started or stopped independently from the home page.
The FTP service uses a Wi-Fi lock and records native FTP start, stop, and failure
events in Diagnostics. Android or device-vendor process management can still
stop a foreground service; verify behavior on the target phone with real clients
and long unattended runs.

## App diagnostics

Open the receipt icon in the home-page app bar to view or copy persistent
diagnostic logs. The receiver records startup/shutdown events, server errors,
one-minute health checks, and Android process-exit details when Android provides
them. Unexpected service loss is recorded when the app detects it on the next
check or restart. The exact cause may be unavailable if Android does not report
a matching process exit.
