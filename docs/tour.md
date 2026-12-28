# App tour

[简体中文](tour.zh-CN.md) | English

The tour appears when the app opens for the first time: a welcome card, then the main buttons one after the other. It
runs over the real page, so there are no pictures to renew. The circle follows the button wherever it is.

The steps are in [tour_steps.dart](../lib/widgets/tour/tour_steps.dart), one line each:

```dart
TourStep(Icons.compare, 'tourCompare', 'tourCompareText'),
```

A step has the icon of the button, a title, and a text. Title and text are keys in
[en-US.json](../assets/translations/en-US.json) and [zh-CN.json](../assets/translations/zh-CN.json). Keys that don't
begin with `tour`, such as `export`, are the names of the buttons in the rest of the app too.

| Change | What to do |
|---|---|
| Text | Change it in both translation files |
| Remove a step | Delete its line |
| Order | Move the lines |
| Add a step | Copy a line, write the icon of the button and two new keys, and add the keys to both translation files |
| A button has another icon | Write the new icon in its line |
| A button has moved | Nothing |
| Circle a whole scrolling row | Add `wholeRow: true` |
| Another text on iOS, which has no camera connection | Add `textWithoutCamera:` and its key |
| Sample photo | Replace [sample.jpg](../assets/tour/sample.jpg) |
| Welcome card, permissions | `_TourState` and `_Permissions` in [tour.dart](../lib/widgets/tour/tour.dart) |
| Show the tour to everyone again | Rename `tour_seen` in [app_settings_state.dart](../lib/state/app_settings_state.dart) |

To find the icon of a button, look up its name in a translation file, and then search `lib/widgets` for the key, such
as `tr('crop')`. The icon is written next to it.

- The button must be on the main page, not in a menu, a dialog, or the settings.
- If the page has the icon twice, the first one is circled.
- A step whose button is not on the screen is skipped. Steps for one layout or one platform can be in the list too.

## Check

**Settings › About › App Tour** shows the tour again. The test goes through it in the three layouts and names the steps
that have lost their button or a text:

```bash
fvm flutter test test/widgets/tour_test.dart
```
