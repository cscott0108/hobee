<p align="center">
  <img src="assets/icon/logo.png" width="96" alt="Hobees logo">
</p>

<h1 align="center">Hobees</h1>

<p align="center">
  A personal fork of <a href="https://github.com/Alokxyz1112/hobee">Hobee</a>, the Reddit media gallery for Android, with the features I wanted added: following lists without logging in, a private in-app gallery, and security options.
</p>

<p align="center">
  <a href="https://github.com/cscott0108/hobee/releases/latest"><img alt="version" src="https://img.shields.io/github/v/release/cscott0108/hobee?label=version&color=red"></a>
  <img alt="platform" src="https://img.shields.io/badge/platform-Android-3DDC84">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-blue">
</p>

## About this fork

[Hobee](https://github.com/Alokxyz1112/hobee) by Alok shows a Reddit user's or subreddit's posts as a photo and video grid. Its **Deep Search** merges live Reddit sources with public archives (Arctic Shift, PullPush) and marks each post Live, Archive or Removed. All of that is still here; see the original project for how it works.

Hobees builds on it to make it more useful day to day and more private:

- follow many subreddits and users as one feed, **without a Reddit login**
- keep saved pictures and videos in a **private gallery** inside the app instead of the phone's gallery
- lock the app, and protect it on networks you don't trust

It installs as its own app (`io.github.cscott0108.hobees`), so it can sit next to the original Hobee. No ads, no analytics, no tracking, and it never uses another app's Reddit client ID.

## What's added

### Following (no login)
- **Following lists**: import subreddits and users by pasting text or picking a .txt/.csv file (`r/name`, `u/name`, Reddit URLs, multireddit links, Reddit's data export CSV). Make several named lists and switch between them.
- **Following feed**: everything on a list in one grid, newest first, fed by the Arctic Shift archive so it works logged out.
- **Smart refresh**: each round checks your 30 most-viewed pages first, then the rest by how long since they were checked. Pages that rarely post are checked less often, at a quiet hour you pick (4 AM by default).
- **Filling back**: after checking for new posts, it adds older history (2 months for subreddits, 6 months for users) with a time estimate.
- **Background refresh** (off by default): keeps one list of your choice up to date every few hours, only on trusted Wi-Fi.
- **Status bar** while a page loads: what it's checking, how many newer and older posts it found, and how old the newest post is. When it's done it also says when the page last updated successfully and, if the check before failed, when that was (kept across restarts).
- **Pages reuse what Following found**: opening a followed subreddit or user shows at once the posts Following has that the page doesn't yet, and if Following read that page in the last 15 minutes the page doesn't ask the servers again (pull down to check anyway).
- **"N new posts" pill**: as soon as you're off the very top, new posts wait instead of moving the grid, and the pill counts every one waiting, also those filling a gap just below the newest post shown. Older history still joins at the bottom.
- **Follow button** on subreddit and user pages, duplicate cleanup across lists, and Back that returns to the list you came from.
- **"Archive is behind" notice**: when Arctic Shift has had no new posts for hours (measured on busy public subreddits), the feed says so, and Redlib fills the gap (below).

### When the archive falls behind: Redlib
**Why:** Arctic Shift sometimes trails Reddit by days, or is down altogether, and Reddit refuses most logged-out requests. Without another source the Following feed and subreddit pages would simply stop getting new posts.

**How:** Hobees reads the newest posts through a [Redlib](https://github.com/redlib-org/redlib) front-end and merges them with the archive by post id. Posts read this way are labelled **Live**.
- **Public instances**: used for the top 30 pages of a list, slowly (one page every few seconds, at most every 30 minutes), trying the instance that last answered first.
- **Your own Redlib** (Settings → Preferred Redlib instance): run Redlib on a computer at home and reach it from the phone over a secure app link (for example SecuRDP), at `http://127.0.0.1:PORT`. Plain http is only allowed to `127.0.0.1`/`localhost`, so nothing leaves the phone unencrypted. Options:
  - **Use only my Redlib**: no fallback to public instances; the status bar says "Secure path not connected" when the link is down.
  - **Keep fresh**: Favourites, Rotation (default: about 40 more pages a pass, in turns through the whole list) or All pages.
  - **Catch up once**: the next pass checks every page right away, without the 30-minute wait.
  - **Fast catch-up** (off by default): 3 s between pages instead of 10 s while catching up, and 5 s in background checks after that, so all of a pass's pages fit in the 8 minutes a check gets. It warns that it's harder on your server and home IP, and turns itself off at the first "too many requests".
  - **Pictures and videos through my Redlib** (off by default, explains the trade-offs).
- The pass reads back until it meets the archive's posts, carries on where the last pass stopped, and shows how long it has left ("12 of 70 · ~5 min left").
- **Background refresh** runs the Redlib pass too, but steps aside while the app's own pass is running so your server isn't asked twice.
- If the Arctic Shift switch is off, Following skips the archive round and your Redlib takes over. Subreddit pages do the same, older posts included (Reddit's listings stop at about 1,000 posts); keyword searches still need Arctic Shift.
- **User and subreddit pages** still get their newest posts through Redlib when Reddit is refusing live reads or the archive fails, and a subreddit refresh counts them ("+N newer").
- **Galleries**: Redlib's listings carry only a gallery's first picture, so Hobees reads that post's own page once, when it comes on screen, and saves all its pictures into every copy of the post. Following, subreddit and user pages then show the whole gallery as one framed block, and its pictures appear together once they've loaded (a slow one holds the rest back for at most 2 seconds).
- **Picture shapes**: Redlib gives no size for many pictures, so Hobees keeps the archive's size or measures the picture once it loads, so tiles keep their real shape instead of turning square.

### Private gallery
- **Hobees gallery** (default save location): downloads go to app-private storage, hidden from the phone's gallery and other apps.
- Export chosen items to the phone's gallery, share them, or delete them.
- **Backup and restore** the whole gallery as one .zip.
- Warns before downloading something you already have, and never saves a host's "removed" placeholder.

### Security and privacy
- **App lock**: fingerprint, face, screen lock or an app PIN; locks on start and after time in the background. Lists can be locked too.
- **Hide from recents**: blanks the app-switcher preview and blocks screenshots.
- **Trusted Wi-Fi**: networks are remembered by name and router ID, so a look-alike network isn't trusted. On untrusted Wi-Fi, loading pauses until you choose to use it once or switch to mobile data.
- **Clean downloads** (from the original app): metadata stripped from saved pictures.

### Viewing
- **Original-shape grid** (masonry) as well as square tiles.
- **Instant viewer**: shows the cached thumbnail right away and fades in the original.
- **Full-size compare**: when a download looks like an earlier one, open both at full size, side by side (they zoom and move together) or flipping between them in place, with each one's resolution.
- **Video duplicates**: matched by file ID, duration and optional multi-frame hashing.
- Pinch to zoom videos, multi-picture posts shown as one framed block, how long ago each post went up.
- **Search tab works without logging in**, and Reddit links can be shared to Hobees or pasted into Open link.
- **Search in Following and on pages** ranks title matches first and also matches usernames, so searching a name finds that user's posts.
- **Type filter** (Images, Videos, Galleries, Text, Links, Docs): tap a type to show only it (green), tap again to hide it (red), once more for off. Types combine, so you can hide just videos and keep pictures and galleries, or show images and galleries together. A single GIF counts as a video.
- **"Collapse duplicates"** works on user and subreddit pages and in Following. While a big page's pictures are being checked, the grid regroups every few seconds, never while you're scrolling.

### Settings and troubleshooting
- **Settings search**: a field pinned at the top filters settings by name and a few extra words (e.g. "brightness" finds Keep screen on).
- **Server status** (Settings → Troubleshooting, or tap the archive notice): the one place to check the servers. It asks Arctic Shift, PullPush (with your key, if set), Reddit and each Redlib server once, shows each answer as it arrives along with how far behind the archives are, and shows your connection and VPN. Tap a server to see its full reply.
- **Speed**: saving measured picture sizes is batched and indexed, so it no longer holds up search, lists, downloads and page loads after a big catch-up.

### Updates
- Every merge to `main` builds a numbered release on GitHub. **Settings → Updates** checks for a newer build and installs it.
- **Archive pace log** (Settings → Archive pace) shows how the archive is responding, and can be saved to Downloads for troubleshooting.

## Install

1. Download the newest `hobees-*.apk` from [Releases](https://github.com/cscott0108/hobee/releases/latest).
2. Open it on your phone and allow "install unknown apps" for your browser or file manager.
3. Later updates can be installed from **Settings → Updates**.

Deep Search and Following work straight away without logging in. Logging in (your own Reddit client ID, see the [original README](https://github.com/Alokxyz1112/hobee#get-your-own-reddit-api-key)) adds the Reddit Home feed.

## Build from source

Requires Flutter 3.47.8, JDK 17 and the Android SDK.

```bash
git clone https://github.com/cscott0108/hobee.git
cd hobee
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

The release is signed with `android/key.properties` if present, otherwise with the debug key. `key.properties`, `*.jks` and `local.properties` are git-ignored; never commit them.

CI (`.github/workflows/build.yml`) runs analyze, test and the APK build on pull requests and on `main`, and publishes a release from `main`.

## Sources

| Source | Needs key? | Used for |
|---|---|---|
| Arctic Shift | No | Following feed, full history |
| Reddit RSS, Redlib (public or your own) | No | Latest posts when logged out or when the archive is behind; full galleries |
| Reddit OAuth API | Your own client ID | Home feed when logged in |
| PullPush | Optional (paid) | Extra archive, off by default |
| Wayback Machine | No | Removed pictures |

Requests are paced and back off when a source is busy. After 5 server errors in a row (e.g. Arctic Shift's HTTP 530 during an outage) a round stops instead of asking every page, and the pages it missed are asked first next time. The archive usually trails Reddit by a few hours, but at times by several days; Redlib covers that gap.

## Known issues

- Background refresh skips runs while the phone is on Wi-Fi it can't recognise (Android hides the name in the background, so a reconnect counts too), unless you use your own Redlib through SecuRDP: then it reads through that link only. The pace log notes each skipped run and why.
- Posts from Arctic Shift can be hours or days behind Reddit; without Redlib the newest posts wait until it catches up.
- PullPush is often slow or unreachable; Server status shows "No answer in 10 s" when it is.
- Public Redlib instances come and go, and some block automated requests; your own Redlib is the dependable option.
- Pictures deleted by their poster are often gone for good unless the Wayback Machine saved them.

## Credits

- [Hobee](https://github.com/Alokxyz1112/hobee) by Alok, the app this fork is built on
- [Arctic Shift](https://github.com/ArthurHeitmann/arctic_shift), [PullPush](https://pullpush.io), [Redlib](https://github.com/redlib-org/redlib) and the Internet Archive
- [gallery-dl](https://github.com/mikf/gallery-dl) and [bdfr](https://github.com/aliparlakci/bulk-downloader-for-reddit) for the original-quality tricks
- Flutter and the package authors in `pubspec.yaml`

## License

MIT, © Alok (original Hobee) and contributors. See [LICENSE](LICENSE).

## Disclaimer

Hobees is an unofficial personal project, not affiliated with or endorsed by Reddit. Respect Reddit's terms, the archives' terms, and the people whose posts you view.
