# Isla

A dynamic island for the MacBook notch, written in Swift and SwiftUI.

Isla sits around the camera housing and opens when you rest the pointer on it, click it, or swipe
down on it with two fingers. It holds your music and audiobooks, today's calendar, the weather, a
file shelf, clipboard history and a quick-capture field, so they don't need their own windows or
menu bar icons.

## Features

**Listening**
- **Now Playing** for anything macOS reports as playing (a browser, Apple Music, Spotify…): artwork
  and animated bars beside the notch, a title peek when the track changes, and a full player when open.
- **Spotify web player** inside the island. Log in once; it keeps playing while the island is closed.
- **Audiobooks**: a built-in player for the books BookPlayer keeps on the Mac, or any folder. Chapters,
  speed from 0.5× to 4×, a sleep timer (preset, custom or end of chapter), and 15 / 30 second skips.
  Books in a folder are shown as a series you can fold down to its title; books and series can be
  hidden or removed from the list without touching the files. BookPlayer itself is never opened or changed.
- **One source at a time**: starting any audio pauses the others, inside Isla and out.
- **Go to the source**: clicking the artwork or title opens Isla's Spotify or Audiobooks tab, or brings
  the app that's playing to the front. For Chromium browsers it selects the exact tab the sound is
  coming from.
- **Play key**: resumes whatever was heard last, in Isla or another app, even after Isla restarts,
  and falls back to Spotify's daylist. If Spotify's page doesn't start, Isla reloads it and tries again.
- **Volume and brightness**: the keyboard keys show a bar in the notch in place of the system overlay.

**Your day**
- **Today**: weather for your location or a chosen city, and the rest of today's events from the
  calendar accounts added to macOS, with a Join button for video calls.
- **Countdown** beside the notch to the next event.
- **Focus sessions** of 15, 25 or 50 minutes that can switch Do Not Disturb on and off (through two
  Shortcuts named "Isla Focus On" and "Isla Focus Off"), start an audiobook or Spotify, log the session
  in your Obsidian daily note, and nudge you away from sites and apps you list.

**Capturing**
- **Quick capture**: Control-Option-Space anywhere drops a one-line field out of the notch, and Return
  adds the line to a note in your Obsidian vault without opening Obsidian.
- **Calendar from captures**: a capture that mentions a time or date ("dinner with Sam tonight",
  "call the dentist at 3pm Friday", "essay due Dec 5") is also added to the calendar you choose,
  with an Undo button. A clock time also comes back in the notch as a reminder.
- **Clipboard**: the last 15 pieces of text you copied, kept in memory only. Click one to paste it.
- **Shelf**: drag files onto the notch to park them, then drag them back out or AirDrop them. New
  screenshots can land here too.

**Around the edges**
- **Bluetooth**: a banner when a device connects; earbuds show each bud's charge.
- **Downloads**: an indicator and size while a browser download is running.
- **Battery**: charger and low-battery alerts.
- **Full screen**: nothing drops out of the island while a full-screen app is in front.
- **Hidden mode**: Isla shows nothing and ignores hovering, single clicks and swipes until the notch is
  double-clicked. Audio keeps playing. Headphone buttons keep working through a nameless "Isla" entry
  in Control Center's Now Playing, or Isla can stay out of Now Playing entirely.

## Requirements

- A Mac with macOS 14 Sonoma or later. It works without a notch too, centred at the top of the screen.
- Xcode 15 or later to build it. There is no prebuilt download, and Isla can't go on the App Store
  because it relies on system features the App Store doesn't allow (see Limitations).

## Building

1. Clone the repository and create `Config/Local.xcconfig` with your own settings:

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   PRODUCT_BUNDLE_IDENTIFIER = com.yourname.isla
   ```

   Your team ID is in Xcode under Settings → Accounts; a free personal team works. Signing with a real
   team keeps macOS permissions (Accessibility, Calendar…) across rebuilds. This file isn't committed.
2. Open `Isla.xcodeproj` and press Run.
3. Each build also copies the app to `dist/Isla.app`. Copy that into Applications to install or update;
   launching a new copy quits the old one.

Setting `ISLA_DIAGNOSTICS_DIR` in `Config/Local.xcconfig` makes Isla keep a small local event log
(`isla-events.log`: what started, paused and was pressed) in that folder. Leave it unset for none.

After adding or removing a Swift file, regenerate the project with `python3 tools/genproj.py .`

## Permissions

Isla asks for each of these the first time a feature needs it. Isla has no server of its own and keeps
everything on your Mac. Apart from the Spotify page you open in it, its only network request is the
weather lookup (Open-Meteo, by location or city).

| Permission | Used for |
| --- | --- |
| Accessibility | The play, volume and brightness keys, and pasting from clipboard history |
| Calendars | Showing today's events, and adding events from quick captures |
| Location | Local weather (not needed if you type a city) |
| Bluetooth | Connection banners and earbud battery levels |
| Automation (your browser) | Finding the tab that's playing, and checking the site during focus sessions |
| Files and folders | Your Obsidian vault, BookPlayer's books, Downloads (for the indicator) and the screenshot folder |

## Limitations

- Now Playing information comes from MediaRemote, a private macOS framework, through
  [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter). Brightness uses the private
  DisplayServices framework. A macOS update can break either.
- The Spotify tab drives Spotify's own web player page, so changes to that page can break its controls.
  It needs a Spotify account and follows Spotify's terms like any browser would.
- Finding the playing browser tab uses the tab Chrome, Brave, Edge or Arc marks as playing sound (read
  through Accessibility), and remembers it for when the audio is paused. Safari, and audio Isla never
  saw playing, fall back to matching the track title against tab titles, then to bringing the browser forward.
- Hidden mode hides Isla itself. macOS can still show Isla in Activity Monitor, and the Spotify tab's
  audio in Control Center's Now Playing.
- Dates in captures are read with macOS's own date detection, so unusual phrasing may be missed or
  misread. Every calendar event Isla adds can be undone from the notch.

## Licence

MIT, see `LICENSE`. The bundled mediaremote-adapter keeps its own BSD 3-Clause licence.

## Credits

Now Playing access uses [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter)
(BSD 3-Clause, see `Vendor/mediaremote-adapter/LICENSE`), with a small change to its launcher script so
it can load the adapter from a `.dylib`.

Isla isn't affiliated with Apple, Spotify, BookPlayer, Obsidian or Notion.
