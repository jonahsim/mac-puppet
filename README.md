# Mac Puppet

Control your Mac from your iPhone: see its screen, hear it, type and click.

| Mode | What you get | The Mac needs |
|---|---|---|
| **Video** | Screen, sound and control | Mac Puppet Helper |
| **Trackpad** | Trackpad, keyboard, volume and brightness, with no picture. Protected video keeps playing on the Mac | Mac Puppet Helper |
| **Rescue Mode** (lifebuoy button) | Screen and control, slower and without sound, for when the helper isn't running or you're logged out | Screen Sharing |

The Mac must be awake (see [Keeping the Mac awake](#keeping-the-mac-awake)).
Video and Rescue Mode work while it's locked. After a restart, unlock it in
person first if FileVault is on.

## Setup

Mac Puppet is source only: there are no prebuilt apps, so you build and sign
both yourself.

You need:

- A Mac with macOS 14 or later, Xcode 26 or later and
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- An iPhone with iOS 17 or later.
- An Apple ID, free or in the paid Developer Program.
- To connect from anywhere, [Tailscale](https://tailscale.com) on the Mac and
  iPhone with the same account. It's optional nearby.

If the commands below say they need Xcode, run
`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` first.

### 1. Configure signing

Add your Apple ID in **Xcode → Settings → Accounts** and install the iOS platform
under **Components**. Then, in your clone of this repository:

```bash
Scripts/configure.sh
```

It writes your team ID and your own bundle IDs to `Config/Local.xcconfig` (not
committed) and runs `xcodegen`. If you have several teams, it lists them; run it
again with one. You can instead copy `Config/Local.xcconfig.example` and fill it
in. Keep the file: with new bundle IDs you get new apps, without the old ones'
settings and permissions.

### 2. Build the Mac helper

```bash
xcodegen
xcodebuild -project MacPuppet.xcodeproj -scheme MacPuppetHelper \
  -derivedDataPath DerivedData -allowProvisioningUpdates build
mkdir -p ~/Applications
ditto "DerivedData/Build/Products/Debug/Mac Puppet Helper.app" "$HOME/Applications/Mac Puppet Helper.app"
open "$HOME/Applications/Mac Puppet Helper.app"
```

### 3. Allow access on the Mac

A new install opens a setup window. You can reopen it from the menu bar with
**Set Up & Pair iPhone…**.

- **Screen & System Audio Recording:** allow it, then use the window's
  **Relaunch** button.
- **Accessibility**, to move the pointer and type. On some macOS versions the
  pane is called **System & App Protection Override**; add the helper with **+**
  if it isn't listed.
- **Mac's Sound** and **Network and Bluetooth:** allow what macOS asks.
- Optional: **Open at Login**; **Screen Sharing**, used by Rescue Mode (leave
  **VNC viewers may control screen with password** off); and
  [SleepGuard](#keeping-the-mac-awake).

### 4. Build the iPhone app

1. Open `MacPuppet.xcodeproj`, choose your iPhone and press Run.
2. If asked, turn on **Settings → Privacy & Security → Developer Mode** on the
   phone, and trust your profile under **General → VPN & Device Management**.
   Then press Run again.

### 5. Pair

1. On the Mac, choose **Set Up & Pair iPhone…**, then **Show Code**. If Tailscale
   is connected, the code also carries the Mac's address.
2. Scan it with the iPhone's **Camera** app, tap the link and confirm.

Or use **Copy Link** or **Copy Key** on the Mac, and paste on the app's pairing
screen (Universal Clipboard carries it across). The app's welcome screens then
ask for local network access and the Mac's address; each can be skipped.

### Updating and signing expiry

To update, pull the new code, quit the helper, repeat the commands in step 2 and
press Run in Xcode.

The iPhone app **stops opening when its signing expires**: after a year with a
paid Apple Developer account, or 7 days with a free Apple ID. Once it has, press
Run in Xcode again to install a freshly signed copy over it. If Xcode reports an
expired certificate, first create a new **Apple Development** certificate under
**Settings → Accounts → Manage Certificates**. Rebuilding before the expiry date
doesn't necessarily extend it. **Don't delete the app**, or you lose its settings
and keys.

## Connecting

Choose **Video** or **Trackpad**, enter the Mac's Tailscale name or `100.x.y.z`
address, and tap **Connect**. The app picks the route:

- **Your phone's hotspot**, if the Mac is on it.
- **Tailscale**, if the phone has Wi-Fi or cellular data.
- **Direct Wi-Fi** otherwise, with no network needed. Keep the Mac in the same
  room, with Wi-Fi on for both. (Turning Wi-Fi off in Control Center is fine;
  turning it off in Settings isn't.)

On Wi-Fi with no internet (a plane, a hotel login page), tap **Use local offline
connection** while connecting, reconnecting or after Tailscale fails.

Video and Trackpad are encrypted end to end on every route, with your access key
and a new key each time.

For **Rescue Mode**, enter your Mac account name and password. Use it over
Tailscale: on plain Wi-Fi it also works, but the screen and what you type are
**not encrypted**.

### Wake up Mac

Tap **Wake up Mac** to check for up to 30 minutes. Leave Wi-Fi on for
nearby discovery. Away from the Mac, enter its Tailscale address first.
The phone also checks an active Personal Hotspot. It doesn't start a
hotspot or change the Mac's wake schedule.

The Mac has to become reachable during that window. A brief maintenance
wake may end before networking or the helper is ready. When the helper
answers, the app opens a short Trackpad session without capture, waits for
four heartbeats and sends a notification. Connect within five minutes if
the Mac is offline and SleepGuard is in Auto.

Allow notifications when asked. On iOS 26 or later the app requests
background time. Follow the status under the button. If background time
is unavailable, leave Mac Puppet open and it will prevent auto-lock
until it finishes. Cancel stops the check. Connect stops it and opens
your selected mode immediately.

### If the Mac has no network

If the Mac is awake and nearby but offline, enter your Personal Hotspot's name
and password once, then tap **Send Hotspot to Mac**. The request goes over
Bluetooth, encrypted with the access key. The Mac joins the hotspot, the app
connects, and the Mac leaves again after 5 minutes with no phone connected.

iPhones hide an unused hotspot. To have the app wake it for you, make a shortcut
named **Reset Hotspot** in the Shortcuts app: *Set Personal Hotspot Off*, *Wait*
1 second, *Set Personal Hotspot On*.

## Controls

One finger works in one of two styles, switched from the toolbar:

| Gesture | Trackpad style | Touch style |
|---|---|---|
| One-finger drag | Move the cursor | Pan the view |
| Tap | Click at the cursor | Click where you tap |
| Press and hold, then drag | Click-drag | Click-drag from there |
| Two-finger tap | Right-click | Right-click there |
| Two-finger drag | Scroll | Scroll |
| Pinch | Zoom the view (Trackpad mode: zoom on the Mac) | Zoom the view |

In Video and Trackpad modes, swipe three fingers sideways to change desktops,
up for Mission Control or down for App Exposé.

In Video, showing the keyboard switches to touch style and hiding it switches to
trackpad style. To bring the keyboard back, use the toolbar or hold two thumbs
still.

- **Toolbar** sits above the keyboard. Tap **…** to switch from keys to Mac
  controls and the laptop icon to switch back. In Video, hiding the keyboard
  centers the picture on the full screen. The controls fade after four seconds.
  Tap a black margin or tap with three fingers to bring them back.
- **Input lock** keeps the connection open and blocks pocket presses. Hold the
  padlock in Mac controls for one second to lock, then hold it again to unlock.
  The keyboard hides while locked and returns if it was open.
- **Sticky fingers** stay on until tapped again. With **②**, tap with one
  finger to right-click or drag to scroll. In Video and Trackpad, **③** lets
  you perform all three-finger swipes with one finger.
- **Keyboard bar** has sticky ⌘ ⌥ ⌃ ⇧ (tap ⌘, then `c`, for ⌘C). Swipe along
  the keys for the arrows. Esc and Tab are on the far left.
- **Clipboard** in Video and Trackpad works on demand. Tap ⌘, ⌥, then `c` to
  copy selected Mac text to the iPhone. Use ⌘⌥V to put iPhone text on the Mac
  clipboard and paste it. Allow paste access if asked. Ordinary ⌘C and ⌘V
  still work within the Mac.
- **Space bar:** hold and drag to move the Mac's text cursor.
- **Dictation:** use the keyboard's microphone. In Video with the keyboard
  hidden, tap the toolbar microphone.
- **Sound** (Video): tap the sliders to turn phone sound on or off. With it off,
  the phone's volume buttons set the Mac's volume. With it on, the Mac plays
  through the phone and the buttons set the phone's volume.
- **Display off** (Video): the display button stops the picture and sound, so
  file transfers go as fast as in Trackpad mode. The pointer, keyboard and Mac
  controls keep working. Tap it again to bring both back. The Mac keeps
  capturing its screen meanwhile, so for protected video use Trackpad.
- **Displays:** in trackpad style the cursor crosses between displays and Video
  follows it. The next-display button jumps there.

The app reconnects when you return to it, and retries a dropped connection for
two minutes.

## File sharing

Share one downloaded file or folder on the iPhone and one folder on the Mac.
Selections persist across connections. Files travel on their own encrypted
connection, opened beside each Video or Trackpad session over the same route,
so a transfer never holds up the picture or the pointer. Keep Mac Puppet in
the foreground. Backgrounding the app, locking the phone or disconnecting
ends access. Rescue Mode and wake checks don't provide file access.

- **From the iPhone**, open **File Sharing** on the connect screen and choose
  an item in Files. Use **On My iPhone** or a downloaded item. A cloud provider
  may fetch an entire file to the phone when opened. Files hidden inside
  another app's private storage are unavailable.
- **From the Mac**, open the helper's menu and choose **File Sharing → Share
  Folder with iPhone**. In the connected phone toolbar, tap the sliders,
  then **Mac Files**. Browse folders and jump to any byte offset. Each page
  shows up to 4096 bytes as UTF-8 or hex.
- Shares start read-only. Enable edits on the device holding the file. Use
  **Stop Sharing** there to revoke access. A folder includes its descendants.
  Avoid sharing folders with secrets. Symlinks and hard-linked files are
  excluded. Any process running as your Mac user with access to the helper's
  private Unix socket can use the iPhone grant, including local coding agents.

### Speed

Nothing is copied ahead of time, so each read that depends on the one before
costs one round trip to the phone. The helper's **File Sharing** menu shows
that time, and so does `Tools/puppet_files.py link`. Through an international 
Tailscale relay it can be half a second; over Direct Wi-Fi or the hotspot it 
is a few milliseconds. Tailscale decides between relay and direct by itself
(`tailscale ping <phone>` shows which). With the Mac in the same room, connect
over the hotspot or Direct Wi-Fi for bulk work.

To keep the round trips few, ask for many ranges in one request and keep
several requests going at once. Small replies overtake large ones, and still
come back in about one round trip while a large one is under way.

Bulk data is sent at a steady pace that rises while the link keeps up and
drops when replies come back late. Over a relay on cellular, expect 0.2 to
0.7 MiB a second. On routes with a round trip over 0.1 seconds the pace stops
at 1 MiB a second: pushed harder, a relay stalls for many seconds and takes
the picture and the pointer with it. Video and files share the link's
capacity, so Trackpad mode, or Video with the display off, leaves the most for
files.

### Mac commands and coding agents

Run from the project root with Python 3. Omit the relative path for a single
shared file. For a shared folder, supply paths relative to it.

```bash
Tools/puppet_files.py link
Tools/puppet_files.py stat
Tools/puppet_files.py ls
Tools/puppet_files.py stat books/wiki.zim
Tools/puppet_files.py read 0 80 books/wiki.zim | hexdump -C
Tools/puppet_files.py bench books/wiki.zim
```

`link` prints whether the phone is linked, the route (`tailscale`, `direct` or
`hotspot`) and the round trip in seconds. `bench` times small, batched,
concurrent and bulk reads of one file.

Use `PhoneFile` as a seekable Python binary stream, or
`Link` for several ranges or several requests at once. Libraries that scan
the whole stream will transfer that much data.

```python
from Tools.puppet_files import Link, PhoneFile

with PhoneFile("books/wiki.zim") as file:
    file.seek(-16, 2)
    checksum = file.read(16)

link = Link()
header, tail = link.read("books/wiki.zim", [(0, 80), (126_999_999_984, 16)])
```

For a fixed-size edit, get the version from `stat`, check the bytes with
`read`, then supply up to 256 KiB of replacement bytes on stdin. For example,
to replace the first four bytes of a test file:

```bash
printf 'ABCD' | Tools/puppet_files.py write 0 'VERSION_FROM_STAT' test.bin
```

Writes check the file version and overwrite existing bytes in place. They
can't create, resize, or delete files. Avoid simultaneous editors. Writes
aren't transactional, so verify the affected range after a disconnection
or error before retrying.

### Socket protocol

Other programs can talk to the helper directly at
`~/Library/Application Support/Mac Puppet Helper/files/control.sock`, a Unix
stream socket. This is protocol 2. A connection stays open and carries any
number of requests, in any order and overlapping. Closing it cancels whatever
it still had running.

Every message, both ways, is `[UInt32 length][UInt8 kind][UInt32 id][body]`,
integers big-endian. `length` counts everything after itself (5 plus the body)
and is at most 1 MiB. You choose each request's `id`; everything about that
request carries it.

| Kind | Direction | Body |
|---|---|---|
| 27 request | to helper | JSON |
| 31 body | to helper | the bytes of a `write`, in one or more messages |
| 30 cancel | to helper | empty |
| 28 reply | from helper | JSON |
| 29 data | from helper | the bytes of a `read`, in pieces as they arrive |

Requests:

```json
{"op": "link"}
{"op": "stat", "path": "books/wiki.zim"}
{"op": "list", "path": "books", "offset": 0, "version": "…"}
{"op": "read", "path": "books/wiki.zim", "version": "…", "ranges": [[0, 80], [4096, 8192]]}
{"op": "read", "path": "books/wiki.zim", "version": "…", "ranges": [[1200, 512, 8, 0, 1]]}
{"op": "write", "path": "test.bin", "version": "…", "offset": 0, "count": 4}
```

- `stat` replies with `name`, `directory`, `size`, `version`, `writable` and
  `protocol` (2). `list` adds up to 128 `entries` (folders end in `/`) and
  `next`, the `offset` for the following page.
- `read` takes 1 to 1024 `[offset, count]` ranges totalling at most 4 MiB. Its
  reply has `counts`, the bytes read for each range (fewer than asked only at
  the end of the file), and then exactly that many bytes follow as data, the
  ranges back to back in the order asked. Pass the `version` from `stat` and a
  read fails with `changed` if the file is no longer that version.
- A range can follow pointers on the phone, which saves a round trip for
  each: `[offset, count, width, base, scale]` reads a little-endian unsigned
  integer of `width` (4 or 8) bytes at `offset`, then reads `count` bytes at
  `base + value * scale`. Three more numbers add a second pointer, read where
  the first one led. The data for such a range is each pointer's bytes, then
  the `count` bytes, and its entry in `counts` includes the pointers. A
  pointer that lies or leads outside the file fails the whole request with
  `invalid`. `limits.hops` in the `link` reply (2) says a helper has this.
- `write` needs `version` and is followed by exactly `count` bytes (1 to
  262144) of body. The reply carries the new `version`.
- `link` is answered by the helper alone: `protocol`, `connected`, and when
  connected `route` and `rtt` (seconds), plus `limits` (`ranges`, `bytes`,
  `inFlight`, `hops`).
- The helper keeps 16 requests in flight to the phone and queues the rest in
  order. Nothing times out while the link is alive: wait as long as you like,
  or send a cancel. A link that goes silent for 10 seconds fails everything
  pending.
- A failure is a reply with `error` (for people) and `code` (for programs):
  `busy`, `disconnected`, `changed`, `not_shared`, `not_found`, `read_only`,
  `denied`, `invalid` or `io`. It ends the request, even when some
  data has already arrived.

## Keeping the Mac awake

SleepGuard is an optional background job that decides when the Mac may sleep,
even with the lid shut.

```bash
sudo ./SleepGuard/install.sh     # install or update
sudo ./SleepGuard/uninstall.sh
```

Choose a mode under **Keep Awake** in the helper's menu:

| Mode | Behavior |
|---|---|
| **Auto** (default) | Awake throughout Video and Trackpad sessions and for five minutes after disconnect. Otherwise awake while online and either charging above 10% or above 40% battery |
| **Always Awake** | Awake regardless of battery or network |
| **Normal Sleep** | Sleeps as usual |

- **A shut Mac stays awake on battery too** and can get warm in a bag. Choose
  Normal Sleep before packing it. If the lid is already shut when you do, it
  sleeps immediately.
- With an external monitor, choose Normal Sleep *before* shutting the lid.
- Auto waits five minutes after internet loss. A connected phone keeps it
  awake even offline or below the usual battery thresholds. Reconnecting
  restarts the five-minute window on the next disconnect. Rescue Mode runs
  outside the helper, so SleepGuard can't detect it.
- Use Always Awake if you may need to send the Mac your hotspot later. After
  stopping for low battery, Auto resumes at 45% or when charging.

For terminal shortcuts, add these to `~/.zshrc`:

```bash
alias autosleep='"/Library/Application Support/MacPocketSleep/mode.sh" auto'
alias nosleep='"/Library/Application Support/MacPocketSleep/mode.sh" on'
alias yessleep='"/Library/Application Support/MacPocketSleep/mode.sh" off'
alias sleepstatus='"/Library/Application Support/MacPocketSleep/mode.sh" status'
```

## Security

- **The access key is full control.** Anyone who has it and can reach the helper
  can see and hear the Mac, type and click as you, copy and paste through its
  clipboard, use a folder you've shared, and send it a hotspot to join. Treat the
  pairing code and link like a password. A link opened on the iPhone goes to
  whichever app claims `macpuppet://`, so check that Mac Puppet is what opens.
- The key is random, made by the helper, and doesn't expire. It's stored in a
  file only your Mac user can read
  (`~/Library/Application Support/Mac Puppet Helper/key`) and in the iPhone's
  Keychain. To replace it, quit the helper, delete that file, reopen the helper
  and pair again.
- **Video, Trackpad and file sharing are encrypted** between the phone and the
  helper: TLS 1.2 with a key derived from the access key and a fresh key exchange
  per connection, so a recording can't be decrypted later with the access key
  alone. The hotspot request over Bluetooth is sealed with the access key only,
  so a recorded one could be opened by someone who later gets the key.
- The helper listens on TCP 5917 on its Tailscale address and on 5918 for
  nearby phones, where it drops anything not from direct Wi-Fi or a hotspot.
  It advertises itself over Bonjour and Bluetooth.
- **Rescue Mode is not encrypted by the app.** It is VNC to macOS Screen Sharing,
  signed in with your Mac account. Use it over Tailscale.
- **The file-sharing socket has no password.** Its folder is open only to your
  Mac user, but any program running as you can read what the iPhone is sharing,
  and change it if you've enabled edits, while the phone is connected.
- This is a personal project and hasn't had an independent security review.

## Troubleshooting

- **Can't connect:** check that the Mac is awake, the helper is running, and
  Tailscale is connected on both devices.
- **No picture, or can't control:** check the helper's Screen Recording and
  Accessibility permissions, then reopen it.
- **"No access key":** pair again: **Set Up & Pair iPhone… → Show Code** on the
  Mac, then scan it with the iPhone's Camera app.
- **Swipes do nothing:** turn on the ⌃-arrow Mission Control shortcuts in
  **Keyboard → Keyboard Shortcuts**.
- **Logs:** `~/Library/Logs/Mac Puppet Helper.log` and, for sleep decisions,
  `/var/log/macpocket-sleep.log`.

## Limits

- Clipboard transfers support plain text up to 1 MiB, with no automatic sync. Video shows one display at a time.
- If iOS takes a hardware keyboard shortcut, use the sticky keys.
- Shortcuts (including single keys in web players) assume a US keyboard layout.
  Typed text is right on any layout.
- Brightness covers the Mac's own screen, not projectors, and some outputs (such as 
  HDMI) have no volume control. Brightness and pinch-to-zoom on the Mac rely on
  private macOS features that an update could break.

## Contributing

Issues are welcome. This repository receives release snapshots rather than
day-to-day history, so pull requests are applied by hand instead of merged.

## License

[MIT](LICENSE). Rescue Mode uses
[RoyalVNCKit](https://github.com/royalapplications/royalvnc); see
[third-party notices](THIRD_PARTY_NOTICES.md).

Mac Puppet is not affiliated with or endorsed by Apple or Tailscale.
