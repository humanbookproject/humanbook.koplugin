# Human Book for KOReader

![Human Book on a Kobo: Explain on a character, a spoiler-free answer, then a question about a passage.](.github/readme/hero.gif)

Read your [Human Book](https://humanbookproject.com) library in KOReader, in step with your phone and the web.

## Features

- Your library, downloaded to the Kobo.

  <img src=".github/readme/library.png" width="300" alt="The Human Book library on a Kobo, as a grid of covers.">

- Your place, highlights, notes and bookmarks, synced with the web and your phone.

  <img src=".github/readme/continue.png" width="420" alt="Continue from 62%? iPhone, just now. Stay here or Go there.">

- Explain and Chat, without spoilers past where you have read.

## Install

1. Install [KOReader](https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices).
2. Install the plugin with the [App Store](https://github.com/omer-faruq/appstore.koplugin) plugin, or unzip the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) into `.adds/koreader/plugins/`.
3. Restart KOReader.
4. Tap **H > Sign in** and scan the code with your phone.

A coding agent such as Claude Code can follow these steps for you.

## What it sends

To `api.humanbookproject.com` and `auth.humanbookproject.com`:

- your reading position and device name
- highlights, notes and bookmarks
- the passage and question when you use Explain or Chat
- books you add, and feedback you send

## Tested on

Kobo Clara Colour, Kobo software 4.45, KOReader v2026.07.1.

Found a problem? Open an issue.

Licensed under the GNU General Public License v3.0.
