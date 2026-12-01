# ATLAS enrollment proof of concept

This experimental tool enrolls a disposable Android 15 Google Emulator instance in
ATLAS using Android's development Device Owner path. It is not factory QR
provisioning, hardware attestation, or a supported TAKWERX command. It does not
reset Android or replace an existing Device Owner. The host has root access to the
emulator, so do not treat it as a hardware-secured device.

Use a fresh, trusted ATLAS provisioning QR image or its JSON payload. The QR is a
credential: do not paste it into a terminal command, commit it, or share it. The
tool trusts the QR as the source of the ATLAS server and APK signing certificate;
check its provenance before use. The download must be on the server's hostname;
HTTP downloads are accepted because the APK signature is verified against the QR.

The PoC requires macOS, a TAKWERX Android Emulator with root adb and no
existing owner, ATLAS agent, or Android accounts, a JDK, and an Android SDK with
platform 36 and build tools 36.0.0 (`apksigner`, `aapt`, and `d8`). These are extra development
prerequisites, not requirements of TAKWERX itself. Run `takwerx init` first; the
enrollment command starts Android if needed. Point `ANDROID_SDK_ROOT` at the SDK
if it is not in `~/Library/Android/sdk`. Set `ATLAS_ADB_DEVICE` if the emulator
does not use the default serial `emulator-5574`.

```bash
takwerx atlas enroll --check /path/to/atlas-qr.png
ANDROID_SDK_ROOT=/path/to/android-sdk takwerx atlas enroll /path/to/atlas-qr.png
```

The first command validates the payload without contacting Android or the
server. The second starts Android, downloads and checks the agent, installs it,
assigns Device Owner, and launches the agent's provisioning activity. Complete
any permission prompts, then verify the device and its last sync in the ATLAS
console. A started activity is not proof of enrollment. If provisioning fails
after Device Owner is assigned, a reset may be needed before retrying;
`takwerx reset` erases Android data. The tool leaves existing devices untouched
and never initiates a reset.
An Android reset does not delete the ATLAS-side device record. If the agent asks
to confirm an existing device, use its security code directly in Android or remove
the old record in the ATLAS console; never pass that code to this tool. In testing,
removing the old record and reopening the agent completed enrollment.

Private temporary files are removed on normal exit, interruption and termination,
including from Android. A forced termination, host crash, or loss of adb can leave
copies behind in the system temporary directory or `/data/local/tmp/takwerx-atlas.*`;
remove those securely. Root on the host or emulator can read the credentials
while provisioning. APK signature verification does not authenticate a QR from
an untrusted source.

The internal Android activity API is version-specific. Restart persistence,
multiple-device identity, ATLAS policy enforcement, interaction with TAKWERX's
boot-time settings, redroid, Windows and Linux remain unverified.