<p align="right"><sub><b>English</b> · <a href="PRIVACY.zh-CN.md">简体中文</a></sub></p>

# Privacy

Paperboat collects no information about you. Its apps have no accounts, send nothing to us and contain no analytics or tracking. This policy says what they keep, and where.

<sub>Updated 30 December 2026</sub>

## Between your devices

Your devices connect to each other, over your local network or over Tailscale. No server of ours is in between, and we never see what you do.

The first time, two devices are paired: the Mac that has the windows shows a six-digit code that you enter on the other device, or you pair with a password set on that Mac. After that, everything they send each other is encrypted with TLS: the picture, sound, clicks, keys, the clipboard, the microphone and the files you send, open or download.

Apple Watch reaches a Mac through your iPhone: the iPhone passes the watch's requests and the pictures of your windows along, and the watch keeps no pictures once the app is closed. For the watch face, it keeps the name of the Mac you last looked at, the name of the app in front, and the time.

Paperboat Host announces itself on your local network under its Mac's name, so that Paperboat can find it. Paired devices know each other's names.

## What stays on your devices

- Pairing keys are files in `~/Library/Application Support/Paperboat` that only your user account can read.
- Settings and the apps' logs also stay on the device. The apps never send them anywhere.
- Files you drop on a window from the other Mac are saved in the Downloads folder of the Mac that has the windows, and stay there until you remove them.
- Files you download from a Mac to an iPhone, iPad, or Apple Vision Pro are kept in Paperboat's folder in the Files app, and stay there until you remove them.

## Permissions

macOS asks you before Paperboat can use any of these. Each is used only for what is listed here.

- **Screen & System Audio Recording, Paperboat Host:** to capture the windows you bring over or look at, the entire screen when you open it on an iPhone, iPad, or Apple Vision Pro, and the sound you choose to hear.
- **Accessibility, Paperboat Host:** to move those windows and to pass your clicks, scrolling and keys to the Mac.
- **Files and folders, Paperboat Host:** to show the Mac's folders on a paired iPhone, iPad, or Apple Vision Pro when you open Files there, and to send, save and move the files you choose.
- **Local Network, all apps:** to find your other devices and connect to them.
- **Microphone, Paperboat:** so that apps on the other Mac can use this Mac's microphone. Paperboat turns the microphone on only while one of those apps is recording, and the sound goes only to your other Mac. You can switch this off in the Paperboat menu.

To reach a Mac on another network, Paperboat can use Tailscale, if you install its app or turn on built-in Tailscale in Paperboat Host. Tailscale is a separate service with its own privacy policy. Paperboat's connections stay encrypted with TLS when they pass through it.

## Changes and questions

If this policy changes, this file will change with it, along with the date at the top. To ask about it, [open an issue on GitHub](https://github.com/JunJayDev/paperboat/issues).
