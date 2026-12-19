# Human Book for KOReader

<img src=".github/readme/hero.gif" width="360" alt="Human Book on a Kobo: Explain on a character, a spoiler-free answer, then a question about a passage.">

Read your [Human Book](https://humanbookproject.com) library in KOReader, in step with your phone and the web.

## Features

- Your library, downloaded to the Kobo.

  <img src=".github/readme/library.png" width="300" alt="The Human Book library on a Kobo, as a grid of covers.">

- Your place, highlights, notes and bookmarks, synced with the web and your phone.

  <img src=".github/readme/continue.png" width="420" alt="Continue from 62%? iPhone, just now. Stay here or Go there.">

- Explain and Chat, without spoilers past where you have read.

## Install

1. Install [KOReader](https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices).
2. Install the plugin with the [App Store](https://github.com/omer-faruq/appstore.koplugin) or [Storefront](https://github.com/ultimatejimmy/storefront.koplugin) plugin, or unzip the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) into `.adds/koreader/plugins/`.
3. Restart KOReader.
4. Tap **H > Sign in** and scan the code with your phone. No H? See [Menu not visible](#menu-not-visible).

A coding agent such as Claude Code can follow these steps for you.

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

### I can't check for updates

**Check for updates** is in **H › Settings**, or **Tools › Human Book › Settings**. If you can't reach it, reinstall: update with the App Store or Storefront plugin, or unzip the [latest release](https://github.com/humanbookproject/humanbook.koplugin/releases/latest) into `.adds/koreader/plugins/`, replacing the old folder. You stay signed in.

## Tested on

Kobo Clara Colour, Kobo software 4.46, KOReader v2026.07.1.

Found a problem? Open an issue and attach `.adds/koreader/crash.log` from the Kobo. Human Book writes what it was doing there, without your sign-in or your books' text.

Licensed under the GNU General Public License v3.0.
