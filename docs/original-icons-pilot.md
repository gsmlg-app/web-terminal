# Original icon pilot — pinned review candidate

This branch migrates only `TerminalAppBar` and its `SessionMenu`. It uses the real
unpublished `duskmoon_icons` package through a Git override pinned to
`2306473b03bd14f42072e21c4e138d1ff8e92567`, at `packages/duskmoon_icons` in
<https://github.com/duskmoon-dev/duskmoon-flutter.git>.
[Flutter PR #35](https://github.com/duskmoon-dev/duskmoon-flutter/pull/35)
contains the candidate; its source metadata pins
[design PR #4](https://github.com/duskmoon-dev/design/pull/4) at
`ccac4a2788219b4714b67b32a28917aad2b11fef`.
Dependency resolution fetches that exact Git commit and does not require a
sibling checkout. No package is published, and the existing
`duskmoon_ui: ^1.11.1` dependency and other locked Duskmoon 1.11.1 packages remain
independent of this pilot.

## SDK and merge gate

The candidate requires Flutter >=3.50 and Dart >=3.14. The pilot was validated
with Flutter 3.50.1 / Dart 3.14.0. WebTerminal's declared Flutter >=3.47 / Dart
>=3.13 minimum and its manual release workflow's Flutter 3.47.7 pin are unchanged.
That release baseline cannot satisfy the candidate's SDK requirements and has
not been validated with these icons. Keep this PR in draft until an explicit
SDK/release decision makes the app, CI, and release toolchains compatible, and
the focused runtime tests pass. The icon pilot does not authorize a framework
upgrade or release.

## Migrated references

| Existing glyph | Original reference | Preserved meaning |
| --- | --- | --- |
| bookmarks_outlined | DmIcons.bookmarks | Saved session snapshots |
| fullscreen / fullscreen_exit | DmIcons.fullscreen / fullscreenExit | Enter / exit fullscreen |
| arrow_drop_down | DmIcons.caretDownSolid | Open session switcher |
| add | DmIcons.add | New session menu |
| terminal | DmIcons.terminal | Local shell |
| cloud | DmIcons.cloudSolid | Remote SSH shell |
| folder | DmIcons.folderSolid | SFTP file manager |

The 7 rendering sites cover 8 distinct names. Fullscreen continues to select its
glyph from `TerminalTabLoaded.isFullscreen`, dispatch the same BLoC event, and
retain existing tooltips and semantic labels. Session creation callbacks and
menu actions are unchanged. Child glyphs are decorative, so parent controls own
their accessible labels. No names are inferred from font code points or stripped
provider suffixes, and none of the symbols is treated as a software brand.

The widget tests assert canonical ID plus variant and continue to test fullscreen
transitions, session selection, menu callbacks, and accessibility. Run the two
target files under `test/screens/terminal/widgets/` before enlarging the pilot.
The rest of WebTerminal's Material and custom icon usages have not been migrated.

## Validation limits

The pinned Git dependency was resolved using Flutter 3.50.1 with certificate
verification enabled. The focused analyzer and five-file format check passed;
the analyzer reported four existing Material import deprecation infos. The two
widget suites were attempted, but the existing sqlite3 native hook's downloader
failed certificate-chain verification before test bodies ran. This is not a
passing runtime result. No native hook or TLS verification behavior was changed.
