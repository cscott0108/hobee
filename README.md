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
- **Status bar** while a page loads: what it's checking, how many newer and older posts it found, and how old the newest post is.
- **"N new posts" pill** that counts only posts newer than what you've seen.
- **Follow button** on subreddit and user pages, duplicate cleanup across lists, and Back that returns to the list you came from.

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
- **Video duplicates**: matched by file ID, duration and optional multi-frame hashing.
- Pinch to zoom videos, multi-picture posts shown as one framed block, how long ago each post went up.
- **Search tab works without logging in**, and Reddit links can be shared to Hobees or pasted into Open link.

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
| Reddit RSS, Redlib | No | Latest posts when logged out |
| Reddit OAuth API | Your own client ID | Home feed when logged in |
| PullPush | Optional (paid) | Extra archive, off by default |
| Wayback Machine | No | Removed pictures |

Requests are paced and back off when a source is busy. The archive usually trails Reddit by a few hours, so the newest posts can take a while to appear.

## Known issues

- Background refresh skips runs while the phone is on untrusted Wi-Fi.
- Posts from Arctic Shift can be a few hours behind Reddit.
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
