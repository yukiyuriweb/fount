# Fount

A lightweight, native macOS RSS reader that shows every article as its original web page.

Many readers re-render articles in their own reader view, which breaks code blocks and layouts on sites such as Zenn and Qiita. Fount loads the page itself in WebKit, so it looks exactly as it does in Safari.

- Article Only (on by default) hides the site's header, sidebars and footer around the article, leaving the article itself exactly as the site draws it; pages where the article can't be told for sure are shown whole
- Three panes: feeds, articles, and the article's web page
- The article list shows each title with its feed, its time, a faint two-line excerpt from the feed, and the feed's thumbnail
- A sparkle before the feed marks unread articles you are likely to open, guessed from the articles you opened and scrolled past before (shown once a few weeks of reading history have built up)
- RSS 2.0, RSS 1.0 (RDF) and Atom
- Paste a page URL (e.g. `https://zenn.dev/topics/swift`) and Fount finds its feed
- Import subscriptions from OPML (e.g. exported from NetNewsWire)
- Refreshes on launch, every 30 minutes and on waking from sleep; unread count in the Dock; the menu bar icon turns yellow past 100 unread, red past 200, and dims when there are none, and can show the count beside it too
- Closing the window keeps Fount in the menu bar, still refreshing, so articles that busy feeds push out of their latest items aren't missed; clicking the menu bar item opens the window again, and right-clicking it shows Refresh, Show Unread Count in Menu Bar (off by default), Open at Login (on by default) and Quit
- Written in Swift with AppKit and WebKit only — no Electron, no dependencies

## Requirements

- macOS 27 or later
- Xcode 27 or later (Swift 6.4+)

## Build

```sh
./build.sh
```

This produces `build/Fount.app`. `./build.sh --install` also copies it to `~/Applications`.

## Usage

- ⌘N adds a feed. ⌘R refreshes all feeds.
- In the article list: `j` / `k` next / previous article, `Space` / `Shift-Space` scroll the page, `o` or `Return` open in the browser, `m` toggle read, `l` toggle Save for Later.
- Save for Later keeps articles independently from feeds without automatic expiry. Extracted bodies are stored locally under `~/Library/Application Support/Fount/saved/` without rendering them, and pages remain displayed as their original web pages with scroll position restored. Use File › Add URLs to Save for Later… to import multiple URLs at once. Each week, up to three unread items saved at least 30 days ago are surfaced at random under From Your Archive.
- ⌘K marks all articles in the current feed as read. ⇧⌘U shows unread articles only; articles you read stay listed until the next ⌘R, so you can go back to them.
- Scrolling the article list marks the articles that scroll past its top as read, and clears the page so the article just read doesn't distract from picking the next.
- ⇧⌘R, or the page button in the toolbar, turns Article Only on or off for all pages, without reloading the one being read.
- ⌘-click a link in the page to open it in your browser: the one picked in Article › Browser, or the system default. ⌘+ / ⌘- zoom the page; ⌥⌘+ / ⌥⌘- change the size of the article titles in the list.

Subscriptions and articles are stored in `~/Library/Application Support/Fount/state.json`.

## License

[MIT](LICENSE)
