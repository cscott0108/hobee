# Hobee (personal fork)

Flutter/Dart Android app: grid browser for Reddit users' and subreddits' media. The work plan is in `PLAN.md`; follow its phases in order.

## Main point (keep after compaction)
- The goal is to find and fix bugs the user misses. Look for them everywhere: test results, logs, and the app's own screens.
- When debugging on the phone, look at the full screen, feed included, if that helps.
- A bug you spot along the way: go ahead and fix it, on a branch with tests, and say what you found. New features and changes in behavior still need a summary and a yes first. Merge or publish only when the user says so.
- This repo is public: no usernames, subreddit names, list names or screenshots in commits, PRs or files here.

## Working rules
- Before editing code, give a short summary of the planned change and wait for confirmation. (Bug fixes: see the main point.)
- Small, focused commits, one per logical step. Don't touch unrelated code.
- Keep the app working without Reddit login. Don't add tracking, analytics or ads.

## Commands
- `flutter pub get`
- `flutter analyze` (must be clean)
- `flutter test` (must pass; tests live in `test/`, SQLite via `sqflite_common_ffi`)
- `flutter build apk --release` (falls back to debug signing if no keystore)

## Code map (lib/)
- `models.dart`: `Post`, `MediaItem` (url = original, thumb, preview), `parseMedia`, `originalOf`
- `gallery.dart`: media grid (`SliverGrid`, `_cols = 3`, square tiles); `anchoredOffset` scroll anchoring
- `viewer.dart`: full-screen viewer; `PhotoFallback` tries URLs in order
- `feed.dart`: feed screen; `api.dart`: OAuth API (`oauth.reddit.com`, needs login), `pathFor`, `fetchMore`
- `auth.dart`: OAuth login with user-supplied client ID
- `public_sources.dart`: no-login sources (Reddit RSS, Redlib) – **users only** today
- `deep_search.dart`, `archive.dart`, `archive_ui.dart`: Deep Search (Arctic Shift / PullPush, Live/Archive/Removed)
- `dedupe.dart`: duplicate collapse (exact URL + dHash, cached in SQLite `phash`)
- `db.dart`: SQLite schema and cache (`posts`, `cursors`, …)
- `filters.dart`: view filters, `effectiveSource()`; `settings.dart`: settings screen
