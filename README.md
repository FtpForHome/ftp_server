# ftp_server

A new Flutter project.

## FTP server soak test

The opt-in soak test starts the FTP listener, keeps an authenticated control
connection alive with `NOOP` heartbeats, and reconnects every ten minutes. It
requires an available private IPv4 network interface and runs for the duration
you select. This checks the Dart FTP listener and protocol; it does not simulate
Android killing or suspending the background service.

In PowerShell, run it for one hour:

```powershell
$env:FTP_SOAK_DURATION = '1h'
flutter test test/ftp_server_soak_test.dart
Remove-Item Env:FTP_SOAK_DURATION
```

Use `'1d'` instead of `'1h'` for a 24-hour soak. The test is skipped by default
so regular test runs do not block for hours.

## App diagnostics

Open the receipt icon in the home-page app bar to view or copy persistent
diagnostic logs. The receiver records startup/shutdown events, server errors,
one-minute health checks, and Android process-exit details when Android provides
them. Unexpected service loss is recorded when the app detects it on the next
check or restart. The exact cause may be unavailable if Android does not report
a matching process exit.
