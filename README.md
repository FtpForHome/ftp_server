# ftp_server

Android FTP receiver with a native foreground service. Flutter is used for the
settings UI; FTP, download-job processing, and battery snapshots are handled by
native Android code.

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

## Native FTP download jobs

There is no local HTTP download listener. After authenticating to FTP, clients
can use the virtual `/.receiver/` folder:

- Upload a UTF-8 JSON job to `.receiver/jobs/<id>.json`, for example
  `{"id":"job_123","url":"https://example.test/video.mp4","fileName":"video.mp4"}`.
- Read `.receiver/results/<id>.json` for `queued`, `running`, `completed`, or
  `failed` status and download details.
- Read `.receiver/status.json` on demand for the FTP port/state and the latest
  battery snapshot.

Job IDs may contain letters, digits, `_`, and `-` (up to 64 characters). Job
uploads are limited to 32 KB. The native service processes one download at a
time, streams it into the configured download folder, and retains job/result
records for up to 30 days. Only HTTP(S) download URLs are accepted. The app's
FTP service owns its sockets and has an ongoing notification with a Stop FTP
Server action. FTP is unencrypted; use it only on a trusted network.

The service uses a Wi-Fi lock and records native FTP and download events in
Diagnostics. Android or device-vendor process management can still stop a
foreground service; verify behavior on the target phone with real clients and
long unattended runs.

## App diagnostics

Open the receipt icon in the home-page app bar to view or copy persistent
diagnostic logs. The app records native FTP and download job events, storage
errors, and Android process-exit details when Android provides them.
