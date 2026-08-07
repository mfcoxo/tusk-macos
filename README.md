<p align="center">
  <img src="docs/new_icon.png" width="320" alt="Tusk icon" />
</p>

# Tusk

* Minimal, native macOS PostgreSQL client
* Built in SwiftUI for macOS 14+

> This is a fork of [Tusk by Shape-Machine](https://github.com/Shape-Machine/tusk-macos).
> It tracks upstream and adds the improvements described below.

---

## What's different in this fork

This fork focuses on making the data browser and everyday navigation faster and more
capable. In short:

* **Editing** — edit cells in place with a double-click, and open `json` / `jsonb` cells
  in a dedicated editor that formats and validates the JSON before saving. Delete selected
  rows from the context menu.
* **Columns your way** — show, hide, reorder, and pin columns per table, and add *derived
  columns* that surface a value from inside a JSON blob as a real, sortable column.
* **Following the data** — foreign-key values render as clickable links that open the
  referenced table filtered to the matching rows; links can also be configured by hand.
  Linked tabs show an exact row count.
* **Quick Open palette** (⇧⌘O) — jump to any table across every connected database with
  fuzzy, multi-token search.
* **Deep links** — a `tusk://` URL from a script, note, or terminal opens a table,
  optionally filtered to a single row.
* **Session restore** — the open tabs and connections come back the way you left them on
  the next launch.
* **Query flow** — cancel a running query, and a redesigned results footer.
* **Smaller touches** — middle-click to close a tab, a settings window for fonts and page
  size, hideable schemas, plus grid readability and resize fixes and a new app icon.

See [docs/features.md](docs/features.md) for the full feature breakdown.

---

<h3 align=center><a href="https://github.com/Shape-Machine/tusk-macos/releases/download/v2026.06.04-00/Tusk-2026.06.04-00.dmg">Download Tusk-2026.06.04-00.dmg</a><small> — macOS 14+</small></h3>
<p align=center>
<em>
Not notarized.<br/>
On first launch right-click → <strong>Open</strong>, or<br/>
run <code>xattr -d com.apple.quarantine /Applications/Tusk.app</code>
</em>
</p>

---

## Non Features

No Electron. No telemetry. No subscription.

---

## Screenshot

![Tusk main window](docs/screenshots/new_welcome.png)
![New grid and tabs](docs/screenshots/new_grids.png)

---

## Sponsor

Tusk is free and open source.
If it's useful to you, consider sponsoring its development.

One-time: [Coffee €5](https://buy.stripe.com/14A28saQ95kI9q93qNes003) · [Supporter €15](https://buy.stripe.com/4gMeVebUddRefOx7H3es004) · [Sponsor €49](https://buy.stripe.com/00w6oI2jD7sQeKt7H3es005)

Monthly: [Hero Coffee €5](https://buy.stripe.com/8x29AU7DXdReeKtaTfes000) · [Hero Supporter €15](https://buy.stripe.com/9B6bJ2f6p5kI59T2mJes001) · [Hero Sponsor €49](https://buy.stripe.com/bJe5kEgat8wUfOx3qNes002)

---

## Development

### Requirements

* macOS 14+
* Xcode 16+
* [xcodegen](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`

### Setup

```sh
git clone https://github.com/mfcoxo/tusk-macos.git
cd tusk-macos
xcodegen generate
open Tusk.xcodeproj
```

```sh
make clean build run
```
