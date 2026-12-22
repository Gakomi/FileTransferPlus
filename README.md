# FileTransferPlus

Local network file transfer for Windows, Linux and Android, with a
FileZilla-style two-pane window. Built with Flutter.

## Use

1. Start the app on both devices. By default each shares all its
   files, from `/` (on Windows, all drives). To share a single folder or make it
   read-only, use **Sharing**.
2. Click the other device under **Nearby devices**. The first time, check that
   both screens show the same number and choose **Allow** on the other device.
   After that, one click is enough.
3. Select items and press the arrow button. They go to the folder open in the
   other pane.

Double-click a file to open it. A remote file is downloaded to a temporary
folder first; changes to that copy are not sent back.

You can also drag items to the other pane or onto one of its folders, and drop
files from Dolphin, Nautilus or Windows Explorer onto the remote pane.
Right-click, or press and hold on a touch screen, to copy, paste, rename or
delete on either device. Shortcuts: Ctrl+C, Ctrl+V, F2, Delete, Ctrl+Shift+N.
Deleting is permanent.

Devices are found through mDNS and UDP broadcast. If a network blocks both, use
**Enter address** with the pairing code shown on the other device.

Connections are encrypted. Devices you allowed, and anyone with the pairing
code, can read and change everything shared that your account can; create a new code
to revoke all access.

## USB cable

On Linux and Windows, an Android phone on a USB cable appears under **Nearby
devices** with a USB icon, next to its Wi-Fi entry. This needs:

- `adb` on the computer. If there is none, the app downloads Google's Android
  platform-tools into its own data folder at startup
- **USB debugging** on the phone, under Developer options, allowed for this computer
- FileTransferPlus open on the phone, with sharing on

## Firewall

The app uses UDP 45454 (discovery) and TCP 45455 (transfers). At startup it
checks ufw, firewalld or Windows Firewall and, if needed, asks for permission to
open these ports. To undo that:

- ufw: `sudo ufw delete allow 45454/udp && sudo ufw delete allow 45455/tcp`
- firewalld: `sudo firewall-cmd --permanent --remove-port=45454/udp --remove-port=45455/tcp && sudo firewall-cmd --reload`
- Windows, as administrator: `netsh advfirewall firewall delete rule name=FileTransferPlus`

The scripts included in the download are stricter: they open the ports to
private networks only.

- Linux (ufw or firewalld): `sudo ./firewall.sh`, undo with `sudo ./firewall.sh remove`
- Windows: `powershell -ExecutionPolicy Bypass -File firewall.ps1`, undo with `-Remove`

If port 45455 is taken, the app picks another one and shows it in the window.

## Android

"All files access" is needed to browse and share the phone's storage. Android
keeps some system folders closed to all apps. Google Play restricts this permission to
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
