# Human Book with SimpleUI

[SimpleUI](https://github.com/doctorhetfield-cmd/simpleui.koplugin) replaces KOReader's start page with a home screen and a navigation bar. You can put Human Book on the navigation bar, with its own H icon.

| On the navigation bar | Tapped |
| --- | --- |
| <img src="../.github/readme/simpleui.png" width="316" alt="SimpleUI's home screen with a Human Book button, an H, on its navigation bar."> | <img src="../.github/readme/simpleui-menu.png" width="316" alt="The Human Book menu open over SimpleUI's home screen: Library, Sync, Account, Settings, Send feedback."> |

## 1. Create a quick action

1. Open **Simple UI › Settings › Quick Actions › Custom Quick Actions** and tap **Create Quick Action**.
2. Name it **Human Book**.
3. Choose **System Actions**, then:
   - **Human Book** opens the Human Book menu: Library, Sync, Sign in or Account, Settings and Send feedback, plus Chat and Add to library with a book open.
   - **Human Book: Library** opens your library.
   - **Human Book: Sync** syncs straight away.
4. Tap **Save**.

## 2. Add it to the navigation bar

Open **Simple UI › Settings › Navigation Bar › Tabs** and add **Human Book**.

## 3. Use the H icon

A new quick action shows a gear. To show the H instead:

1. With the Kobo plugged in, copy `.adds/koreader/plugins/humanbook.koplugin/icons/humanbook.svg` to `.adds/koreader/settings/simpleui/sui_icons/`.
2. Open **Simple UI › Settings › Quick Actions › Quick Actions Icons**, tap **Human Book**, then **Browse…**, and choose `humanbook.svg`.

## Without SimpleUI

The same actions work anywhere KOReader offers actions: on a gesture (**Settings › Taps and gestures › Gesture manager**) or in Neo QuickSettings.
