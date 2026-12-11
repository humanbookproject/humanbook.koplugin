# Human Book for KOReader

![Two Kobo screens. On the left, a passage from Frankenstein is selected and the menu shows Explain and Chat first. On the right, the chat explains the passage.](.github/readme/hero.png)

Read your [Human Book](https://humanbookproject.com) library in KOReader, in step with your phone and the web.

Each Human Book release publishes a build here. Install instructions: https://humanbookproject.com/install

## What it does

- Shows your Human Book library and downloads its books.
- Keeps your place, highlights, notes and bookmarks in step with the web and your phone.
- Answers questions about a passage: select it and tap **Explain** or **Chat**.

## Install

1. Install the plugin in one of two ways:
   - With the [App Store plugin](https://github.com/omer-faruq/appstore.koplugin): open **Tools > App Store**, find Human Book and tap **Install**.
   - By hand: download `humanbook.koplugin.zip` from the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) and unzip it into KOReader's `plugins` folder. On a Kobo, that is `.adds/koreader/plugins/`.
2. Restart KOReader, open the menu, tap the **H** tab and then **Sign in**, and scan the QR code with your phone.

To update, tap **H > Settings > Check for updates**.

## What it sends

The plugin connects to `api.humanbookproject.com`, and to `auth.humanbookproject.com` to sign in. It sends:

- your reading position and the device's name, so your other devices can open the book where you stopped
- your highlights, notes and bookmarks
- the passage and your question when you use Explain or Chat
- books you add to your library
- feedback and ratings you send

## Tested on

A Kobo Clara Colour with Kobo software 4.45 and KOReader v2026.07.1. The plugin needs KOReader v2026.07.1 or later.

Found a problem? Open an issue.

Licensed under the GNU General Public License v3.0.
