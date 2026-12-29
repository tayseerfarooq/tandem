<p align="center"><img src="docs/icon.png" width="112" alt=""></p>
<h1 align="center">Tandem</h1>
<p align="center">Use your Android phone from your Mac: see its screen, click and type on it, and handle calls, texts and files.</p>

<p align="center">
  <img src="docs/mirror.png" width="250" alt="An Android home screen in a phone-shaped window on the Mac">
  <img src="docs/calls.png" width="330" alt="Recent calls and a dial box with a country code">
</p>

Tandem is two small native apps, one for the Mac and one for the phone. They find each other with Bonjour and talk directly over your Wi-Fi. There is no account, no server, and nothing leaves your network.

## What it does

- **Mirroring.** The phone's live screen in a phone-shaped window, with its sound playing on the Mac.
- **Control.** Click, drag, scroll and type. Paste from the Mac. Back, Home and Recents have buttons and shortcuts.
- **Unlocking.** If the phone is locked, type its PIN on the Mac. The PIN is used once and never saved.
- **Calls.** Answer, decline and dial from the Mac, with country codes, recent calls and synced contacts.
- **Messages.** Read your texts as they arrive and reply from your own number. One-time codes get their own notification, and one click copies them.
- **Call audio.** Talk through the Mac's microphone and speakers over Bluetooth. *Experimental, see below.*
- **Notifications.** They appear in Notification Center, and you can reply to messages there.
- **Menu bar.** Battery, the latest code, recent texts and calls, and Answer or Hang Up. It can open at login and stays on when the window is closed.
- **Clipboard and files.** Copy on the Mac and paste on the phone. Drop files on the window to send them. On the phone, use Share, then **Send to Mac**.

<p align="center">
  <img src="docs/messages.png" width="300" alt="Text conversations from the phone, with unread ones marked">
  <img src="docs/chat.png" width="300" alt="A text conversation on the Mac">
</p>
<p align="center">
  <img src="docs/call.png" width="330" alt="An incoming call shown on the Mac">
</p>
<p align="center">
  <img src="docs/contacts.png" width="270" alt="Contacts synced from the phone">
  <img src="docs/unlock.png" width="205" alt="Typing the phone's PIN on the Mac">
  <img src="docs/phone.png" width="185" alt="The Tandem app on the phone">
</p>

## Requirements

- A Mac with macOS 14 or later, and Xcode
- A phone with Android 10 or later
- Android SDK (platform 36) and JDK 17
- Both on the same Wi-Fi

There are no ready-made downloads yet, so you build it yourself.

## Set it up

1. Build the Mac app and open it:
   ```bash
   ./mac/build.sh && open mac/dist/Tandem.app
   ```
2. Turn on USB debugging on the phone and connect it by cable. Then find its serial and install Tandem on it:
   ```bash
   adb devices
   ./deploy.sh YOUR_SERIAL
   ```
   Set `JAVA_HOME` to your JDK 17 and `ANDROID_HOME` to your Android SDK first.
3. On the phone, open Tandem and tap **Pair a Mac**. On the Mac, choose the phone. Check that both show the same six digits.
4. On the phone, turn on what you want the Mac to be able to do.

The cable is only needed for installing.

**Xiaomi, Redmi and POCO:** also turn on *Install via USB* in Developer options before installing, then Autostart and background pop-ups from the Tandem screen.

**Skip the "Start recording or casting?" question.** Android asks every time a new sharing session starts. You can allow Tandem permanently over USB:

```bash
adb shell appops set com.tayseer.tandem PROJECT_MEDIA allow
```

After that, your paired Mac can show the phone's screen without anyone tapping the phone.

**Call audio.** In Tandem on the Mac, open Settings, Calls, and click **Set Up Bluetooth**. Then tap Pair on the phone and accept the request macOS shows. Both have the same number, and you have about 30 seconds. Tandem only ever uses that phone, never your other Bluetooth devices. Bluetooth connects only for calls you answer or place on the Mac. Click **Test** next to Bluetooth to check the connection without making a call.

## Limits

- Call audio relies on macOS's old hands-free API. Pairing and connecting work on macOS 26.2 with a Xiaomi 11 Lite NE, but **sound has not been confirmed on a real call yet**. Reports are welcome.
- Messages covers SMS. Picture messages (MMS) and RCS chats aren't shown, and reading a text on the Mac doesn't mark it read on the phone. WhatsApp and similar apps appear under Notifications.
- Texts are sent from your SIM, so your carrier's normal prices apply.
- Screens that apps protect, such as banking apps, show as black. That is Android's rule.
- Android 15 and later hides the text of some sensitive notifications from other apps.
- From Android 15, locking the phone ends the sharing session.
- Android doesn't let apps read the clipboard in the background. To copy from phone to Mac, use the **Clipboard to Mac** quick settings tile.
- Remote unlock works with a PIN or password, not a pattern.
- Tested on a Xiaomi 11 Lite NE (Android 13) for pairing, mirroring, call history and the Bluetooth connection, and on an Android 15 emulator for everything except call audio.

## How it stays private

- The phone accepts a new pairing only while its pairing screen is open. The six digits come from a P-256 key agreement in which the Mac commits to its key first, so a device in the middle can't steer both screens to the same number.
- Each later connection proves both sides hold the pair key, then makes fresh AES-256-GCM keys.
- Pair keys live in the Mac's Keychain and behind the Android Keystore.
- Texts, contacts and call history are kept in memory on the Mac and never written to its disk. Notifications you allow are kept by macOS as usual.
- The Mac can touch the phone only while it is showing the phone's screen.
- Clipboard entries that password managers mark as secret are not sent.

This is a personal project and the protocol has not had an outside security review.

## Working on it

| Folder | What's there |
|---|---|
| `mac/` | SwiftUI and AppKit app, Swift Package, no dependencies |
| `android/` | Kotlin and Jetpack Compose app |
| `mac/testapp.sh` | Builds a copy with its own identity that runs scripted commands, for testing against an emulator |

The two halves share one wire format: length-prefixed encrypted frames carrying JSON, H.264, PCM sound or file chunks. Start with `Link.swift` and `Link.kt`.

## License

[MIT](LICENSE)
