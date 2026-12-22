# FileTransferPlus

Local network file transfer for Windows, Linux and Android, with a
FileZilla-style two-pane window. Built with Flutter.

## Use

1. Start the app on both devices. Each shares one folder, by default
   `Downloads/FileTransferPlus`; change it under **Sharing**.
2. Pick the other device from the list, or enter its address, and type the
   pairing code shown on that device.
3. Double-click a file, or select items and press the arrow button. They go to
   the folder open in the other pane.

Connections are encrypted, and the pairing code protects against
impersonation. Anyone who has the code can open the shared folder, so create a
new code to revoke access.

## Firewall

The app uses UDP 45454 (discovery) and TCP 45455 (transfers). If other devices
cannot find or reach this one, run the script included in the download:

- Linux (ufw or firewalld): `sudo ./firewall.sh`, undo with `sudo ./firewall.sh remove`
- Windows: `powershell -ExecutionPolicy Bypass -File firewall.ps1`, undo with `-Remove`

If port 45455 is taken, the app picks another one and shows it in the window.

## Android

"All files access" is needed to browse the phone's storage. Without it, only
the app's own folder is available. Google Play restricts this permission to
certain kinds of apps; installing the APK directly is not affected.

## Release

Pushing a `v*` tag builds all platforms and publishes a GitHub release.

Android only installs an update signed with the same key as the previous
version. Create the key once and keep a backup:

```sh
openssl req -x509 -newkey rsa:4096 -sha256 -days 10000 -nodes \
  -subj "/CN=FileTransferPlus" -keyout key.pem -out cert.pem
openssl pkcs12 -export -name filetransferplus -inkey key.pem -in cert.pem -out release.p12
rm key.pem cert.pem
base64 -w0 release.p12
```

Add two repository secrets: `ANDROID_KEYSTORE_BASE64` (the output above) and
`ANDROID_KEYSTORE_PASSWORD` (the export password).
