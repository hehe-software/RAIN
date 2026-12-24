# Filter assets

EasyList and EasyPrivacy are downloaded as published text and converted with the existing `rain-adblock-cli convert` command. Conversion output is WebKit content-blocker JSON. It does not claim scriptlet parity with the browser extension lists. WebKit compile and network behavior are checked separately.

## Sources

| List | URL |
| --- | --- |
| EasyList | https://easylist.to/easylist/easylist.txt |
| EasyPrivacy | https://easylist.to/easylist/easyprivacy.txt |

Attribution: The EasyList authors (https://easylist.to/). License terms: https://easylist.to/pages/licence.html (the list authors offer GPLv3-or-later or CC BY-SA 3.0-or-later). Rain distributes the lists and its converted rule files under **CC BY-SA 3.0**; see `RainMac/Browser/BundleLayout/Browser/Resources/filter-sources/LICENSE-EasyList.md`. Raw list text, including license header comments, is stored unchanged.

An independent check on 2026-09-27 recorded EasyList SHA256 `1f0b3488978a72aad9a00044b6f36bc2c46d43106bdc714f2240e7d275c6914a` (80,997 converted rules, 56,459 block actions) and EasyPrivacy SHA256 `9820d168c5e7dc450d63dab8e120ad75c94ca9424c3bb13fd83758f55b993142` (56,104 converted rules, 55,253 block actions). Those hashes identify that fetch. Later runs record the hash of the bytes they actually downloaded. Both of those lists were under WebKit's per-list rule limit for that input.

## Commands

From the repo root, using the already-built binary (do not rebuild it here):

```sh
python3 scripts/prepare_filter_assets.py --self-test
python3 scripts/prepare_filter_assets.py
python3 scripts/prepare_filter_assets.py --refresh
```

`--cli` defaults to `native/adblock-ffi/target/debug/rain-adblock-cli`. `--output` defaults to `build/filter-assets`. Downloads use HTTPS only, a 45-second timeout, and a 10 MB cap. Cached files under `build/filter-assets/cache/` are reused only when their bytes match the recorded SHA256. `--refresh` fetches a new generation.

Published files, written only after both lists convert:

- `build/filter-assets/Browser/Resources/filter-sources/easylist.txt`
- `build/filter-assets/Browser/Resources/filter-sources/easyprivacy.txt`
- `build/filter-assets/Browser/Resources/first-run/easylist.json`
- `build/filter-assets/Browser/Resources/first-run/easyprivacy.json`
- `build/filter-assets/Browser/Resources/filter-lists.json`
- `build/filter-assets/Browser/Resources/manifest.json`

`filter-lists.json` uses `version: 1` (the catalog key `FilterListCatalog` decodes). Each entry has `id`, `title`, `url`, `defaultEnabled` true, `level` `standard`, and `updateHours` 24.

`manifest.json` records, per list, the UTC fetch time, exact source URL, source SHA256, and SHA256 of the converted JSON file. It also records converter baseline `ac0f7516abb5fef2cc6bd8464795c3f257c82777` (adblock crate 0.13.3 from that tree's `Cargo.lock`) and license URLs https://easylist.to/ and https://easylist.to/pages/licence.html. The script does not read or write user browsing data.

On macOS an existing `Browser/Resources` directory is replaced with `renamex_np` and `RENAME_SWAP` (`0x00000002` in the macOS SDK `sys/stdio.h`). That swaps the staged and published directories in one call, so a failed publish leaves the previous generation in place. The first publish, when nothing is there yet, is a single `rename`. On other platforms the script falls back to renaming the live directory aside and then renaming the stage into place, and it moves the previous directory back if the second rename fails. That fallback is not atomic: a crash between the two renames leaves no published generation.
