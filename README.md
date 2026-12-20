# Human Book for KOReader

Read your [Human Book](https://humanbookproject.com) library in KOReader, in step with your phone and the web.

<img src=".github/readme/hero.webp" width="100%" alt="Human Book on a Kobo in three steps: Explain on a character, a spoiler-free answer to a follow-up, then a question about a passage.">

## Quickstart

Paste this into your coding agent, with the Kobo plugged in:

```
Install humanbookproject/humanbook.koplugin on my Kobo
```

Or follow the steps yourself, see [Install](#install). Then tap **H › Sign in** and scan the code with your phone's camera.

## Features

### Library

<img src=".github/readme/library.png" align="left" width="33%" alt="The Human Book library on a Kobo, as a grid of covers.">

**H › Library** shows your Human Book library. Tap a book to download it to the Kobo and open it. Downloaded books are in the **Human Book** folder.

Books in your Human Book library support Chat and Explain and work across devices. To add a book that's already on your Kobo, open it and tap **H › Add to library**.

Show it as a grid of covers or a list in **H › Settings › Library view**.

<br clear="left">

### Sync

<img src=".github/readme/sync.png" align="left" width="33%" alt="A page of War and Peace with the prompt: Continue from 62%? iPhone, just now. Stay here or Go there.">

Your place, highlights, notes and bookmarks sync with the web and your phone.

If you have read on another device since, the Kobo offers to take you to that place. **H › Sync** syncs straight away.

<br clear="left">

### Explain and Chat

<img src=".github/readme/explain.png" align="left" width="33%" alt="A chat answering what happens to Prince Vasili later, without going past the reader's page, and offering to include spoilers.">

Select a word or passage and tap **Explain** or **Chat**. **H › Chat** asks about the book as a whole.

Answers stop at your page. If a question needs more, Human Book asks before it includes spoilers.

<br clear="left">

### Your home screen

<img src=".github/readme/simpleui.png" align="left" width="33%" alt="SimpleUI's home screen on a Kobo, with a Human Book button on its navigation bar.">

With [SimpleUI](https://github.com/doctorhetfield-cmd/simpleui.koplugin), Human Book can sit on your home screen's navigation bar.

In **Simple UI › Settings › Quick Actions › Custom Quick Actions**, tap **Create Quick Action** and choose **System Actions › Human Book**. Then add it in **Simple UI › Settings › Navigation Bar › Tabs**.

<br clear="left">

### Other bits and pieces

- Chat on a book that isn't in your library offers to add it. EPUB, PDF, Word, HTML and Markdown work.
- Thumbs up or down on an answer sends feedback with the chat, as does **H › Send feedback**.
- Human Book can turn Wi-Fi back on when the Kobo wakes, so your phone knows where you got to.

## Install

1. Install [KOReader](https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices).
2. Install the plugin with the [App Store](https://github.com/omer-faruq/appstore.koplugin) or [Storefront](https://github.com/ultimatejimmy/storefront.koplugin) plugin, or unzip the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) into `.adds/koreader/plugins/`.
3. Restart KOReader.
4. Tap **H > Sign in** and scan the code with your phone's camera. No H? See [Menu not visible](#menu-not-visible).

## FAQ

### Menu not visible

Tap the top of the screen to open KOReader's menu. The **H** is the first tab. Human Book is also at the end of **Tools** (the wrench), often on its second page.

| The H tab | Tools › Human Book |
| --- | --- |
| <img src=".github/readme/h-tab.png" width="316" alt="KOReader's menu with the H tab first in the row of tabs."> | <img src=".github/readme/tools-human-book.png" width="316" alt="The second page of KOReader's Tools tab, with Human Book last."> |

If you have customized KOReader's tabs with `filemanager_menu_order.lua` or `reader_menu_order.lua` in `.adds/koreader/settings/`, the H isn't shown: use **Tools › Human Book**. To bring the H back, add `"humanbook_tab"` to `KOMenu:menu_buttons` in those files, where you want it, and restart KOReader:

```lua
["KOMenu:menu_buttons"] = {
    "humanbook_tab",
    "filemanager_settings",
    -- the rest of your tabs
},
```

You can also put Human Book on a gesture (**Settings › Taps and gestures › Gesture manager**) or in a quick-menu plugin such as SimpleUI or Neo QuickSettings. Choose the action **Human Book**, which opens this menu, or **Human Book: Library** or **Human Book: Sync**.

With SimpleUI, Human Book can go on your home screen: see [Your home screen](#your-home-screen).

### I can't check for updates

**Check for updates** is in **H › Settings**, or **Tools › Human Book › Settings**. If you can't reach it, reinstall: update with the App Store or Storefront plugin, or unzip the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) into `.adds/koreader/plugins/`, replacing the old folder. You stay signed in.

## Tested on

Kobo Clara Colour, Kobo software 4.46, KOReader v2026.07.1.

### Works with

Tested alongside these, with what to know about each:

| | Notes |
| --- | --- |
| [App Store](https://github.com/omer-faruq/appstore.koplugin) | Installs and updates Human Book. |
| [Storefront](https://github.com/ultimatejimmy/storefront.koplugin) | Installs and updates Human Book; new versions can take a while to appear. |
| [SimpleUI](https://github.com/doctorhetfield-cmd/simpleui.koplugin) | Human Book can go on its navigation bar: see [Human Book with SimpleUI](docs/simpleui.md). If SimpleUI's setup set your home folder, Human Book keeps its books in the folder it first used: see **H › Settings › Download folder**. |
| [Neo QuickSettings](https://github.com/yanllsama/Neo-QuickSettings-for-KOReader) | Its shortcuts can run the **Human Book** actions. |
| Customized menus | `filemanager_menu_order.lua` or `reader_menu_order.lua` hide the H: see [Menu not visible](#menu-not-visible). |

Found a problem? Open an issue and attach `.adds/koreader/crash.log` from the Kobo. Human Book writes what it was doing there, without your sign-in or your books' text.

Licensed under the GNU General Public License v3.0.
