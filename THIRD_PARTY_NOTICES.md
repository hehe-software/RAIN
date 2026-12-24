# Rain for Mac — third-party notices

This file and the exact texts under `licenses/` are the source of truth for
`RainMac/Resources/Credits.html`. Regenerate with `python3 scripts/build_credits.py`;
verify with `python3 scripts/build_credits.py --check`. The standard About Rain
panel loads the bundled Credits.html; the HTML includes the full texts, so it
has no dependency on repository paths or remote resources.

Scope: `RainMacWithProvider` (App Store) and `RainMacDirect` (direct download),
Release, including their AutoFill extension. Sparkle ships only in
`RainMacDirect`; this shared Credits file labels its notice accordingly. The
extension includes the same Public Suffix List; its notice is in the containing
app’s credits.

<!-- credits:start -->
Rain is free software under the Mozilla Public License 2.0. It includes the following components:

## Bundled components

### GRDB.swift

- Version: 7.11.0 (9ed8c8457e00ff9c7aedb3bf213f20a2cfdf509e)
- License: MIT
- Copyright: Copyright (C) 2015-2025 Gwendal Roué
- Source: https://github.com/groue/GRDB.swift/tree/v7.11.0
- Full license texts: [MIT-GRDB.txt](licenses/MIT-GRDB.txt)
- Notice: Uses system GRDBSQLite; the optional custom SQLite sources are not linked.

### GRDB English inflections

- Version: GRDB 7.11.0; Rails reference b2eb1d1c55a59fee1e6c4cba7030d8ceb524267c
- License: MIT
- Copyright: Copyright (C) 2015-2023 Gwendal Roué; Copyright (c) 2005-2019 David Heinemeier Hansson
- Source: https://github.com/groue/GRDB.swift/blob/v7.11.0/GRDB/Utils/Inflections%2BEnglish.swift
- Full license texts: [MIT-GRDB-Inflections.txt](licenses/MIT-GRDB-Inflections.txt); [MIT-Rails-Inflections.txt](licenses/MIT-Rails-Inflections.txt)

### GRDB Swift-derived cursor code

- Version: GRDB 7.11.0; original Swift revision unrecorded
- License: Apache-2.0 WITH Swift Runtime Library Exception
- Copyright: Copyright (c) 2014 - 2018 Apple Inc. and the Swift project authors
- Source: https://github.com/groue/GRDB.swift/blob/v7.11.0/GRDB/Core/Cursor.swift
- Full license texts: [Apache-2.0.txt](licenses/Apache-2.0.txt); [Swift-Runtime-Library-Exception.txt](licenses/Swift-Runtime-Library-Exception.txt)

### ZIPFoundation

- Version: 0.9.20 (22787ffb59de99e5dc1fbfe80b19c97a904ad48d)
- License: MIT
- Copyright: Copyright (c) 2017-2025 Thomas Zoechling (https://www.peakstep.com)
- Source: https://github.com/weichsel/ZIPFoundation/tree/0.9.20
- Full license texts: [MIT-ZIPFoundation.txt](licenses/MIT-ZIPFoundation.txt)

### Sparkle (direct-download version only)

- Version: 2.10.1 (ab7d71291238df6e0492143b120c9b696a35f603)
- License: MIT; bundled external notices include BSD-2-Clause, MIT and Zlib terms
- Copyright: Copyright (c) 2006-2013 Andy Matuschak; Copyright (c) 2009-2013 Elgato Systems GmbH; Copyright (c) 2011-2014 Kornel Lesiński; Copyright (c) 2015-2017 Mayur Pawashe; Copyright (c) 2014 C.W. Betts; Copyright (c) 2014 Petroules Corporation; Copyright (c) 2014 Big Nerd Ranch. All rights reserved. Additional copyrights are retained in the full license text.
- Source: https://github.com/sparkle-project/Sparkle/tree/2.10.1
- Full license texts: [Sparkle.txt](licenses/Sparkle.txt)
- Notice: Linked and embedded only by RainMacDirect. The App Store build RainMacWithProvider does not include Sparkle. The complete upstream LICENSE is reproduced unchanged, including bsdiff/bspatch, sais-lite, Ed25519 and SUSignatureVerifier notices.

### Mozilla Readability

- Version: 0.6.0 (b81a8d97bfd5c6cc6dc2ba7c88eca9e696e62354)
- License: Apache-2.0
- Copyright: Copyright (c) 2010 Arc90 Inc
- Source: https://github.com/mozilla/readability/tree/0.6.0
- Full license texts: [Apache-2.0.txt](licenses/Apache-2.0.txt)
- Notice: Applies to Readability.js and Readability-readerable.js. Original notice also ships in Browser/Reader/Readability-LICENSE.md.

### DOMPurify

- Version: 3.3.0 (36d1fbcc4e3bf035a7306d86df841a4865d018c7)
- License: Apache-2.0 OR MPL-2.0; Rain uses Apache-2.0
- Copyright: Copyright 2025 Dr.-Ing. Mario Heiderich, Cure53
- Source: https://github.com/cure53/DOMPurify/tree/3.3.0
- Full license texts: [Apache-2.0.txt](licenses/Apache-2.0.txt)
- Notice: Applies to purify.min.js. Original dual-license notice ships in Browser/Reader/DOMPurify-LICENSE.

### Public Suffix List

- Version: 2026-10-07_07-28-19_UTC; 3929462652695bad04f0a27afb600974014a3c8b
- License: MPL-2.0
- Copyright: No separate copyright line in the pinned file header; the MPL notice is retained.
- Source: https://github.com/publicsuffix/list/tree/3929462652695bad04f0a27afb600974014a3c8b
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: The full public_suffix_list.dat ships unchanged in the app and AutoFill extension. Shields also contains a trimmed Mozilla-derived suffix list whose original revision is unrecorded. The Rust psl crate embeds generated Mozilla PSL data; its underlying list revision is unrecorded.

### EasyList

- Version: 202609271011; e2a0d8e31c7a994d04d0333374fd328acc877116
- License: CC BY-SA 3.0 (owner-selected option)
- Copyright: The EasyList authors
- Source: https://easylist.to/
- Full license texts: [CC-BY-SA-3.0.txt](licenses/CC-BY-SA-3.0.txt)
- Notice: Attribution: The EasyList authors. The original list text ships in Browser/Resources/filter-sources/easylist.txt. Rain converts it to WebKit content rules in Browser/Resources/first-run/easylist.json and, together with EasyPrivacy, the serialized first-run/engine.dat; these conversions are Rain’s modifications, distributed under the same CC BY-SA 3.0 terms. Full legal text: https://creativecommons.org/licenses/by-sa/3.0/legalcode.txt; the complete text is included below.

### EasyPrivacy

- Version: 202609271011; e2a0d8e31c7a994d04d0333374fd328acc877116
- License: CC BY-SA 3.0 (owner-selected option)
- Copyright: The EasyList authors
- Source: https://easylist.to/
- Full license texts: [CC-BY-SA-3.0.txt](licenses/CC-BY-SA-3.0.txt)
- Notice: Attribution: The EasyList authors. The original list text ships in Browser/Resources/filter-sources/easyprivacy.txt. Rain converts it to WebKit content rules in Browser/Resources/first-run/easyprivacy.json and, together with EasyList, the serialized first-run/engine.dat; these conversions are Rain’s modifications, distributed under the same CC BY-SA 3.0 terms. Full legal text: https://creativecommons.org/licenses/by-sa/3.0/legalcode.txt; the complete text is included below.

### Dark Reader dynamic theme fixes

- Version: 1a1e3afa98e561db6e1a20333f79694229d8fdb2; fixes version 2, updated 2026-06-25
- License: MIT
- Copyright: Copyright (c) 2026 Dark Reader Ltd. All rights reserved.
- Source: https://github.com/darkreader/darkreader/tree/1a1e3afa98e561db6e1a20333f79694229d8fdb2
- Full license texts: [MIT-DarkReader.txt](licenses/MIT-DarkReader.txt)
- Notice: Derived per-site fixes ship in the Raindrop_RaindropDarkMode resource bundle. Rain renamed the engine attributes and CSS variables; the adjacent PROVENANCE.md records the adaptations.

### Brave-derived browser scripts

- Version: Rain iOS baseline 5ff28c5 with Rain Mac adaptations; original Brave revisions unrecorded
- License: MPL-2.0
- Copyright: Copyright (c) 2022 The Brave Authors. All rights reserved.; Copyright 2023 The Brave Authors. All rights reserved.; Copyright (c) 2024 The Brave Authors. All rights reserved.
- Source: https://github.com/brave/brave-ios
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Applies to Browser/Scripts/cookieBlock.js, cosmetic.js, farbling.js, gpc.js, mediaDetection.js, mediaSourceStub.js, rain-isolated.js, rain.js and requestBlocking.js. Their MPL and copyright headers remain in the shipped files. The script headers identify Brave iOS origins; Rain adapted the scripts and isolated-world bridge. This is separate from the 16 embedded resources listed below.

### Brave bundled resources

- Version: 16 of the entries in resources.json; each entry below names its upstream commit
- License: MPL-2.0
- Copyright: No collection copyright line upstream. Notices inside the resources are retained.
- Source: https://github.com/brave/adblock-resources
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Brave publishes this collection under MPL-2.0. The other entries in resources.json are Rain's own scriptlets, also MPL-2.0. Entries adapted from Mozilla, TwitchAdSolutions and a Firefox add-on keep their original licenses, listed below.

### Serialized filter engine

- Version: EasyList + EasyPrivacy 202609271011; upstream commit e2a0d8e31c7a994d04d0333374fd328acc877116
- License: CC BY-SA 3.0 (for both input lists and the serialized conversion)
- Copyright: The EasyList authors
- Source: https://github.com/easylist/easylist/tree/e2a0d8e31c7a994d04d0333374fd328acc877116
- Full license texts: [CC-BY-SA-3.0.txt](licenses/CC-BY-SA-3.0.txt)
- Notice: first-run/engine.dat is exactly EasyList + EasyPrivacy, 6,293,363 bytes, SHA-256 5bd8ad69946b8f7af87bce26d53e5d499b05963b3ac170d472b12dae665f7a8f. Serialization is Rain’s modification under the same CC BY-SA 3.0 terms. The CLI loads resources.json, but its resources payload is not part of the serialized engine bytes; that payload ships separately with its own notices. The original list source texts ship beside the engine.

## Embedded Brave resources

### async-sugarcoat-04394153a7ce417b88e3fe1790a4e6a269bfebe5.js

- Version: brave/adblock-resources f796653e44a36fe3a7b643817262efe4218e532f
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/f796653e44a36fe3a7b643817262efe4218e532f/resources/async-sugarcoat-04394153a7ce417b88e3fe1790a4e6a269bfebe5.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### async-sugarcoat-8a459c41783885dc83d30f5b7da2359091f4e607.js

- Version: brave/adblock-resources f796653e44a36fe3a7b643817262efe4218e532f
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/f796653e44a36fe3a7b643817262efe4218e532f/resources/async-sugarcoat-8a459c41783885dc83d30f5b7da2359091f4e607.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-auto-pip.js

- Version: brave/adblock-resources 1f077c9555e9ecd4fdf9e4d3c7eb14d96733b3d2
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/1f077c9555e9ecd4fdf9e4d3c7eb14d96733b3d2/resources/brave-auto-pip.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-disable-pageview-api.js

- Version: brave/adblock-resources b934f3d6bd5bb1057c05bf321195b59604829b08
- License: MPL-2.0 as published in brave/adblock-resources; the original add-on's BSD-2-Clause license also applies to the parts taken from it
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/b934f3d6bd5bb1057c05bf321195b59604829b08/resources/brave-disable-pageview-api.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-fix.js

- Version: brave/adblock-resources 66bb647befa14c934d028d57ba446b759fa96485
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/66bb647befa14c934d028d57ba446b759fa96485/resources/brave-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-google-maps-fix.js

- Version: brave/adblock-resources 004fa1b5b9174a00bb3ec6922149159cab96ec7d
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/004fa1b5b9174a00bb3ec6922149159cab96ec7d/resources/brave-google-maps-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-video-bg-play-update.js

- Version: brave/adblock-resources 1969bfaf4800e733861c53e3a1dcebefea8380c1
- License: MPL-2.0 as published in brave/adblock-resources; the original work's MIT license also applies to the parts taken from it
- Copyright: Copyright (c) 2017 Mozilla Corporation (upstream video-bg-play notice); additional adaptation notices remain unverified.
- Source: https://github.com/brave/adblock-resources/blob/1969bfaf4800e733861c53e3a1dcebefea8380c1/resources/brave-video-bg-play-update.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt); [MIT-Mozilla-video-bg-play.txt](licenses/MIT-Mozilla-video-bg-play.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-video-bg-play.js

- Version: brave/adblock-resources b934f3d6bd5bb1057c05bf321195b59604829b08
- License: MPL-2.0 as published in brave/adblock-resources; the original work's MIT license also applies to the parts taken from it
- Copyright: Copyright (c) 2017 Mozilla Corporation (upstream video-bg-play notice); additional adaptation notices remain unverified.
- Source: https://github.com/brave/adblock-resources/blob/b934f3d6bd5bb1057c05bf321195b59604829b08/resources/brave-video-bg-play.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt); [MIT-Mozilla-video-bg-play.txt](licenses/MIT-Mozilla-video-bg-play.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-youtube-navigation-fix.js

- Version: brave/adblock-resources 2cf96585096697db757dfbb98b0310444fba454a
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/2cf96585096697db757dfbb98b0310444fba454a/resources/brave-youtube-navigation-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-youtube-playback-speed-fix.js

- Version: brave/adblock-resources 2e44d4e7bc81735e05e07e89c6e6ec39d8dfce92
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/2e44d4e7bc81735e05e07e89c6e6ec39d8dfce92/resources/brave-youtube-playback-speed-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-youtube-theater-fix.js

- Version: brave/adblock-resources e0f0e0d0f82048a133d79fd2356526db6f658691
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/e0f0e0d0f82048a133d79fd2356526db6f658691/resources/brave-youtube-theater-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### brave-yt-sabr-fix.js

- Version: brave/adblock-resources 65cc707a78e25f3e203b6755f7289f01116db3e8
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/65cc707a78e25f3e203b6755f7289f01116db3e8/resources/brave-yt-sabr-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### touch-fix.js

- Version: brave/adblock-resources 91676641fd7cb9e9158ec7dadba1c1594fa86a0c
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/91676641fd7cb9e9158ec7dadba1c1594fa86a0c/resources/touch-fix.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### trusted_types.js

- Version: brave/adblock-resources 9be0012cb125b064cdbfeea51a93cbca8d8e2e8d
- License: MPL-2.0 as published in brave/adblock-resources
- Copyright: No copyright line in the upstream file; authors are recorded in the brave/adblock-resources history.
- Source: https://github.com/brave/adblock-resources/blob/9be0012cb125b064cdbfeea51a93cbca8d8e2e8d/resources/trusted_types.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### vaft-ublock-origin.js

- Version: brave/adblock-resources 60346357addf85035833f3731cb025b058f9600d
- License: MPL-2.0 as published in brave/adblock-resources; the original work's MIT license also applies to the parts taken from it
- Copyright: Copyright (c) 2020-present TwitchAdSolutions Contributors (upstream project notice).
- Source: https://github.com/brave/adblock-resources/blob/60346357addf85035833f3731cb025b058f9600d/resources/vaft-ublock-origin.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt); [MIT-TwitchAdSolutions.txt](licenses/MIT-TwitchAdSolutions.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### video-swap-new-ublock-origin.js

- Version: brave/adblock-resources 60346357addf85035833f3731cb025b058f9600d
- License: MPL-2.0 as published in brave/adblock-resources; the original work's MIT license also applies to the parts taken from it
- Copyright: Copyright (c) 2020-present TwitchAdSolutions Contributors (upstream project notice).
- Source: https://github.com/brave/adblock-resources/blob/60346357addf85035833f3731cb025b058f9600d/resources/video-swap-new-ublock-origin.js
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt); [MIT-TwitchAdSolutions.txt](licenses/MIT-TwitchAdSolutions.txt)
- Notice: Unmodified copy of the upstream file; the bytes match that commit apart from surrounding whitespace.

### Search browser (adapted chrome behaviour)

- Version: driceroland/Search 24f0d6ec6a207517eace99adc263a55002b2d4d6
- License: MIT
- Copyright: Copyright (c) 2026 Office Commun
- Source: https://github.com/driceroland/Search/tree/24f0d6ec6a207517eace99adc263a55002b2d4d6
- Full license texts: [MIT-Search.txt](licenses/MIT-Search.txt)
- Notice: No file is copied. The hidden sidebar's edge rules and the New Tab field's breath are rebuilt on public AppKit API in Rain's own files, which carry this notice. Raindrop's Arc reader (`RaindropImport/ArcBrowserReader.swift`: how the sidebar file is walked) and its space symbol tables (`RaindropImport/ImportAppearance.swift`) are adapted from Search's `ImportArc.swift` at revision a504a1d and carry the same notice. The agent bridge's rules, page-reading scripts and blacked-out pictures (`RainMac/App/Agents/AgentRules.swift`, `AgentPageScripts.swift`, `AgentTools.swift`) are adapted from Search's `AgentControl.swift` and `PageHands.swift` at revision a504a1d and carry the same notice.

## Rust static-library crates

The 47 registry crates below are selected by the static library’s normal dependency graph for aarch64-apple-darwin. MIT is the selected option wherever offered. Build dependencies, dev dependencies and host procedural-macro closures are excluded.

### adblock

- Version: 0.13.3
- License: MPL-2.0
- Copyright: No separate copyright line in the package MPL license. src/url_parser/parser.rs: Copyright 2013-2016 The rust-url developers.
- Source: https://github.com/brave/adblock-rust/
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt); [MIT-form_urlencoded.txt](licenses/MIT-form_urlencoded.txt)
- Notice: src/url_parser/parser.rs offers Apache-2.0 OR MIT; Rain uses MIT for that file.

### addr

- Version: 0.15.6
- License: MIT/Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2016 Rushmore Mushambi
- Source: https://github.com/addr-rs/addr
- Full license texts: [MIT-addr.txt](licenses/MIT-addr.txt)

### aho-corasick

- Version: 1.1.5
- License: Unlicense OR MIT; Rain uses MIT
- Copyright: Copyright (c) 2015 Andrew Gallant
- Source: https://github.com/BurntSushi/aho-corasick
- Full license texts: [MIT-aho-corasick.txt](licenses/MIT-aho-corasick.txt)

### arrayvec

- Version: 0.7.8
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) Ulrik Sverdrup "bluss" 2015-2023
- Source: https://github.com/bluss/arrayvec
- Full license texts: [MIT-arrayvec.txt](licenses/MIT-arrayvec.txt)

### base64

- Version: 0.22.1
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2015 Alice Maz
- Source: https://github.com/marshallpierce/rust-base64
- Full license texts: [MIT-base64.txt](licenses/MIT-base64.txt)

### bitflags

- Version: 2.13.2
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2014 The Rust Project Developers
- Source: https://github.com/bitflags/bitflags
- Full license texts: [MIT-bitflags.txt](licenses/MIT-bitflags.txt)

### either

- Version: 1.18.0
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2015
- Source: https://github.com/rayon-rs/either
- Full license texts: [MIT-either.txt](licenses/MIT-either.txt)

### flatbuffers

- Version: 25.12.19
- License: Apache-2.0
- Copyright: Copyright 2018 Google Inc. All rights reserved.; Copyright 2020 Google Inc. All rights reserved.; Copyright 2021 Google Inc. All rights reserved.
- Source: https://github.com/google/flatbuffers
- Full license texts: [Apache-2.0.txt](licenses/Apache-2.0.txt)
- Notice: The published crate omits a LICENSE file; Apache grant and Google notices are retained in its src/*.rs headers. The full Apache text is copied from the bundled Reader license.

### form_urlencoded

- Version: 1.2.2
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2013-2016 The rust-url developers
- Source: https://github.com/servo/rust-url
- Full license texts: [MIT-form_urlencoded.txt](licenses/MIT-form_urlencoded.txt)

### icu_collections

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_locale_core

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_normalizer

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_normalizer_data

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_properties

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_properties_data

- Version: 2.3.0
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### icu_provider

- Version: 2.3.1
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### idna

- Version: 1.1.0
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2013-2025 The rust-url developers
- Source: https://github.com/servo/rust-url/
- Full license texts: [MIT-idna.txt](licenses/MIT-idna.txt)

### idna_adapter

- Version: 1.2.2
- License: Apache-2.0 OR MIT; Rain uses MIT
- Copyright: Copyright (c) The rust-url developers
- Source: https://github.com/hsivonen/idna_adapter
- Full license texts: [MIT-idna_adapter.txt](licenses/MIT-idna_adapter.txt)

### itertools

- Version: 0.14.0
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2015
- Source: https://github.com/rust-itertools/itertools
- Full license texts: [MIT-either.txt](licenses/MIT-either.txt)

### itoa

- Version: 1.0.18
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/dtolnay/itoa
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

### litemap

- Version: 0.8.3
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### memchr

- Version: 2.8.3
- License: Unlicense OR MIT; Rain uses MIT
- Copyright: Copyright (c) 2015 Andrew Gallant
- Source: https://github.com/BurntSushi/memchr
- Full license texts: [MIT-aho-corasick.txt](licenses/MIT-aho-corasick.txt)

### percent-encoding

- Version: 2.3.2
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2013-2025 The rust-url developers
- Source: https://github.com/servo/rust-url/
- Full license texts: [MIT-idna.txt](licenses/MIT-idna.txt)

### potential_utf

- Version: 0.1.6
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### precomputed-hash

- Version: 0.1.1
- License: MIT
- Copyright: Copyright (c) 2017 Emilio Cobos Álvarez
- Source: https://github.com/emilio/precomputed-hash
- Full license texts: [MIT-precomputed-hash.txt](licenses/MIT-precomputed-hash.txt)

### psl

- Version: 2.1.232
- License: MIT/Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2016 Rushmore Mushambi
- Source: https://github.com/addr-rs/psl
- Full license texts: [MIT-addr.txt](licenses/MIT-addr.txt); [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: Includes generated Mozilla Public Suffix List data under MPL-2.0; underlying PSL revision is unrecorded.

### psl-types

- Version: 2.0.11
- License: MIT/Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2021 Rushmore Mushambi
- Source: https://github.com/addr-rs/psl-types
- Full license texts: [MIT-psl-types.txt](licenses/MIT-psl-types.txt)

### regex

- Version: 1.13.1
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2014 The Rust Project Developers
- Source: https://github.com/rust-lang/regex
- Full license texts: [MIT-bitflags.txt](licenses/MIT-bitflags.txt)

### regex-automata

- Version: 0.4.18
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2014 The Rust Project Developers
- Source: https://github.com/rust-lang/regex
- Full license texts: [MIT-bitflags.txt](licenses/MIT-bitflags.txt)

### regex-syntax

- Version: 0.8.11
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2014 The Rust Project Developers
- Source: https://github.com/rust-lang/regex
- Full license texts: [MIT-bitflags.txt](licenses/MIT-bitflags.txt)

### rustc-hash

- Version: 2.1.3
- License: Apache-2.0 OR MIT; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/rust-lang/rustc-hash
- Full license texts: [MIT-rustc-hash.txt](licenses/MIT-rustc-hash.txt)

### seahash

- Version: 4.1.0; source commit 94b632aeac099031c373599313d5b5f0acbbaec0 from published .cargo_vcs_info.json
- License: MIT
- Copyright: No original copyright notice recovered; published author metadata is not substituted for it.
- Source: https://gitlab.redox-os.org/redox-os/seahash/-/tree/94b632aeac099031c373599313d5b5f0acbbaec0
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)
- Notice: The cached seahash 4.1.0 package declares MIT in Cargo.toml but contains no license file or copyright line. The MIT permission text included here is copied from another pinned MIT crate, not represented as SeaHash’s missing original notice. The upstream repository could not be accessed during round 2; this remains unresolved.

### serde

- Version: 1.0.229
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/serde-rs/serde
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

### serde_core

- Version: 1.0.229
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/serde-rs/serde
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

### serde_json

- Version: 1.0.151
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/serde-rs/json
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

### smallvec

- Version: 1.16.1
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2018 The Servo Project Developers
- Source: https://github.com/servo/rust-smallvec
- Full license texts: [MIT-smallvec.txt](licenses/MIT-smallvec.txt)

### stable_deref_trait

- Version: 1.2.1
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2017 Robert Grosse
- Source: https://github.com/storyyeller/stable_deref_trait
- Full license texts: [MIT-stable_deref_trait.txt](licenses/MIT-stable_deref_trait.txt)

### thiserror

- Version: 1.0.69
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/dtolnay/thiserror
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

### tinystr

- Version: 0.8.4
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### url

- Version: 2.5.8
- License: MIT OR Apache-2.0; Rain uses MIT
- Copyright: Copyright (c) 2013-2025 The rust-url developers
- Source: https://github.com/servo/rust-url
- Full license texts: [MIT-idna.txt](licenses/MIT-idna.txt)

### utf8_iter

- Version: 1.0.4
- License: Apache-2.0 OR MIT; Rain uses MIT
- Copyright: Copyright Mozilla Foundation
- Source: https://github.com/hsivonen/utf8_iter
- Full license texts: [MIT-utf8_iter.txt](licenses/MIT-utf8_iter.txt)

### writeable

- Version: 0.6.4
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### yoke

- Version: 0.8.3
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### zerofrom

- Version: 0.1.8
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### zerotrie

- Version: 0.2.5
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### zerovec

- Version: 0.11.8
- License: Unicode-3.0
- Copyright: Copyright © 2020-2024 Unicode, Inc.; ICU 1.8.1 to ICU 57.1 © 1995-2016 International Business Machines Corporation and others.
- Source: https://github.com/unicode-org/icu4x
- Full license texts: [Unicode-3.0.txt](licenses/Unicode-3.0.txt)

### zmij

- Version: 1.0.23
- License: MIT
- Copyright: No separate copyright line in the cached package license file.
- Source: https://github.com/dtolnay/zmij
- Full license texts: [MIT-itoa.txt](licenses/MIT-itoa.txt)

## First-party components

### Rain, Raindrop, scriptlets and website dark mode engine

- Version: Rain 1.0; shared Raindrop package including darkmode-0.1
- License: MPL-2.0 (first-party code)
- Copyright: Rain’s original work; no separate copyright line in the Raindrop license.
- Source: https://github.com/hehe-software/RAIN
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: These are first-party components. RaindropImport, RaindropModels and RaindropDarkMode are shared Rain code. The engine was relicensed by the same author from Moonflower to MPL-2.0. Rain’s original scriptlet/helper files and generated entries use MPL-2.0. Third-party Dark Reader fixes are separately credited above.

### rain_adblock_ffi

- Version: 0.1.0
- License: MPL-2.0 (first-party Rain wrapper)
- Copyright: Rain’s original native wrapper.
- Source: https://github.com/hehe-software/RAIN
- Full license texts: [MPL-2.0.txt](licenses/MPL-2.0.txt)
- Notice: The static library wrapper is rain_adblock_ffi; the build-time CLI is rain-adblock-cli and the C header is rain_adblock.h.

## Compiler support and source availability

### Rust compiler_builtins

- Version: 0.1.160 in rustc 1.95.0, commit 59807616e1fa2540724bfbac14d7976d7e4a3860
- License: MIT AND Apache-2.0 WITH LLVM-exception AND (MIT OR Apache-2.0); the complete upstream combined notice is retained.
- Copyright: Copyright (c) 2009-2016 by the contributors listed in CREDITS.TXT (for the pre-2019 compiler-rt-derived work); additional source-specific notices may apply.
- Source: https://github.com/rust-lang/rust/blob/59807616e1fa2540724bfbac14d7976d7e4a3860/library/compiler-builtins/LICENSE.txt
- Full license texts: [Rust-compiler-builtins.txt](licenses/Rust-compiler-builtins.txt)
- Notice: Compiler support linked outside the Cargo registry graph. The version and license expression come from library/compiler-builtins/compiler-builtins/Cargo.toml at that rustc commit. The license distinguishes compiler-rt work before and after 2019-01-19.

### LLVM compiler-rt

- Version: Rust 1.95.0 LLVM submodule 1cb4e3833c1919c2e6fb579a23ac0e2b22587b7e
- License: Apache-2.0 WITH LLVM-exception; the full upstream file also retains the legacy University of Illinois/NCSA and MIT notices.
- Copyright: Copyright (c) 2009-2019 by the contributors listed in CREDITS.TXT; Copyright (c) 2009-2015 by the contributors listed in CREDITS.TXT (legacy sections).
- Source: https://github.com/rust-lang/llvm-project/blob/1cb4e3833c1919c2e6fb579a23ac0e2b22587b7e/compiler-rt/LICENSE.TXT
- Full license texts: [LLVM-compiler-rt.txt](licenses/LLVM-compiler-rt.txt)
- Notice: Rust's src/llvm-project gitlink pins this LLVM revision. This supplies the shipped compiler-rt license, including its object-code exception; it does not establish which archive members came from each source file. The referenced CREDITS.TXT and individual assembly-file notices remain unverified.

The source of Rain, its Raindrop package and the native filter engine is at https://github.com/hehe-software/RAIN. The original filter source texts ship
beside the converted CC BY-SA 3.0 JSON and serialized engine; the converted files
use the same terms.

<!-- credits:end -->

## Inventory method — 2026-10-27

Ran in `native/adblock-ffi`:

```sh
cargo tree -e normal --target aarch64-apple-darwin --locked --offline
cargo metadata --format-version 1 --filter-platform aarch64-apple-darwin --locked --offline
```

Cargo tree has no `--lib` selector. The library and CLI use the same package
normal dependencies, with no binary-only optional features. The selected
features on adblock are `embedded-domain-resolver`, `full-regex-handling`,
`single-thread`, `content-blocking`, with default features disabled. The
metadata traversal follows only normal dependencies and stops at proc-macro
targets, whose implementations execute on the build host. This yields 47
registry crates from 61 locked entries. It is a selected source dependency
inventory, not proof that every function survives Release LTO/dead stripping.

Excluded tooling (14 packages):

`displaydoc 0.2.7`, `proc-macro2 1.0.107`, `quote 1.0.47`, `rustc_version 0.4.1`, `semver 1.0.28`, `serde_derive 1.0.229`, `syn 2.0.119`, `syn 3.0.5`, `synstructure 0.13.2`, `thiserror-impl 1.0.69`, `unicode-ident 1.0.24`, `yoke-derive 0.8.2`, `zerofrom-derive 0.1.7`, `zerovec-derive 0.11.6`.

## Exact license-text sources

Round 1 local text copies are byte-for-byte, except the two Swift comment headers
whose `//` prefixes were removed. The Runtime Library Exception is retained
from this repository’s previous sourced transcription; no full Swift license
file was found in the pinned GRDB checkout. Its original Swift revision remains
unrecorded. No text was recreated from memory. Cargo registry paths below
identify the exact cached crate/version, not mutable upstream defaults.

Round 2 adds the CC legal text unchanged. The Rust and LLVM
texts were transcribed mechanically from the complete numbered lines returned
by the web tool for the pinned raw files (line labels removed, LF plus final
newline). Their hashes identify these local copies; no upstream byte-hash
comparison is claimed. The inventory records the upstream URLs and revisions.

Round 3 copies the complete Sparkle 2.10.1 `LICENSE` byte-for-byte from the
resolved package checkout, including all of its external notices. The checkout
and downloaded artifact have identical license bytes.

| Text | SHA-256 | Pinned local source |
| --- | --- | --- |
| [licenses/Sparkle.txt](licenses/Sparkle.txt) | `389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe` | Sparkle 2.10.1, ab7d71291238df6e0492143b120c9b696a35f603, SourcePackages/checkouts/Sparkle/LICENSE; complete combined notice, unchanged |
| [licenses/CC-BY-SA-3.0.txt](licenses/CC-BY-SA-3.0.txt) | `3f941b3b89cf7b8370ceb83cc76d2120d471b58735d8ca60238a751a48d7f72f` | Canonical CC BY-SA 3.0 legalcode.txt; immutable license version 3.0 |
| [licenses/Rust-compiler-builtins.txt](licenses/Rust-compiler-builtins.txt) | `4fd0e54cc9aff6d6200c43efc60d540d05f48009c6643352f719fa3e944ecc3b` | rust-lang/rust 59807616e1fa2540724bfbac14d7976d7e4a3860 library/compiler-builtins/LICENSE.txt; web text transcription |
| [licenses/LLVM-compiler-rt.txt](licenses/LLVM-compiler-rt.txt) | `1bbd4a23b3fc69f3ea7e3d9e00791fce6eb4d5778170f4ae3b66c00b590cd4a7` | rust-lang/llvm-project 1cb4e3833c1919c2e6fb579a23ac0e2b22587b7e compiler-rt/LICENSE.TXT; web text transcription |
| [licenses/Apache-2.0.txt](licenses/Apache-2.0.txt) | `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30` | RainMac/Browser/BundleLayout/Browser/Reader/Apache-2.0.txt |
| [licenses/MIT-DarkReader.txt](licenses/MIT-DarkReader.txt) | `f0a5f835174494f8981b2cbb1a34054d4f887a5c865318650d6a17afe1c7850e` | RaindropDarkMode/Resources/DarkReader-LICENSE (darkmode-0.1) |
| [licenses/MIT-GRDB-Inflections.txt](licenses/MIT-GRDB-Inflections.txt) | `0ab5a6b47d71e44d7cf32a0b6c0f50413bc84df5cd2bdb9016c8f1efa11fcce0` | GRDB.swift 7.11.0 GRDB/Utils/Inflections+English.swift (comment prefix removed) |
| [licenses/MIT-Mozilla-video-bg-play.txt](licenses/MIT-Mozilla-video-bg-play.txt) | `9cbd4e3a2afff4cb003c4d9bb00a7af99efa4648179d8ce758ea0d74ce97a656` | mozilla/video-bg-play LICENSE from master; history candidate 7b034c926f3ab3174120695a59553fb83dbcd74c; pinned correspondence unverified; web text transcription |
| [licenses/MIT-Search.txt](licenses/MIT-Search.txt) | `ecb889fb5ba7a5687cef8f06cbd1ae4473a771947ad9c8e14532e191188886a6` | driceroland/Search 24f0d6ec6a207517eace99adc263a55002b2d4d6 LICENSE |
| [licenses/MIT-TwitchAdSolutions.txt](licenses/MIT-TwitchAdSolutions.txt) | `a44853c689998751375733cdbe94a9676841139c60c9a014a486a9bbb507f916` | ryanbr/TwitchAdSolutions LICENSE from master; historical Brave source tag v68.4.0; pinned correspondence unverified; web text transcription |
| [licenses/MIT-GRDB.txt](licenses/MIT-GRDB.txt) | `9853f9dce81365fcc1d9b46004633354450164b8d17904e92e80c444545f7e87` | DerivedData/SourcePackages/checkouts/GRDB.swift/LICENSE |
| [licenses/MIT-Rails-Inflections.txt](licenses/MIT-Rails-Inflections.txt) | `27b3050a4ee4ad0c48b3063c60116ea6579ee36c6b008ba6d66084b7067f5459` | GRDB.swift 7.11.0 GRDB/Utils/Inflections+English.swift (comment prefix removed) |
| [licenses/MIT-ZIPFoundation.txt](licenses/MIT-ZIPFoundation.txt) | `93a5b6f4c4fcfbca71aaf17f5758d249cf205d5d1c237becc37f14e43af09f6b` | DerivedData/SourcePackages/checkouts/ZIPFoundation/LICENSE |
| [licenses/MIT-addr.txt](licenses/MIT-addr.txt) | `f09adf500d35265ee63ef552f8e61487e09ee549da66eaf0ec7924e3ad7cf14b` | Cargo registry addr-0.15.6/LICENSE; Cargo registry psl-2.1.232/LICENSE |
| [licenses/MIT-aho-corasick.txt](licenses/MIT-aho-corasick.txt) | `0f96a83840e146e43c0ec96a22ec1f392e0680e6c1226e6f3ba87e0740af850f` | Cargo registry aho-corasick-1.1.5/LICENSE-MIT; Cargo registry memchr-2.8.3/LICENSE-MIT |
| [licenses/MIT-arrayvec.txt](licenses/MIT-arrayvec.txt) | `4da95ec4ecb65b738d470b7d762894ad9c97da93e6cbfb18b570fc2c96f4b871` | Cargo registry arrayvec-0.7.8/LICENSE-MIT |
| [licenses/MIT-base64.txt](licenses/MIT-base64.txt) | `0dd882e53de11566d50f8e8e2d5a651bcf3fabee4987d70f306233cf39094ba7` | Cargo registry base64-0.22.1/LICENSE-MIT |
| [licenses/MIT-bitflags.txt](licenses/MIT-bitflags.txt) | `6485b8ed310d3f0340bf1ad1f47645069ce4069dcc6bb46c7d5c6faf41de1fdb` | Cargo registry bitflags-2.13.2/LICENSE-MIT; Cargo registry regex-1.13.1/LICENSE-MIT; Cargo registry regex-automata-0.4.18/LICENSE-MIT; Cargo registry regex-syntax-0.8.11/LICENSE-MIT |
| [licenses/MIT-either.txt](licenses/MIT-either.txt) | `7576269ea71f767b99297934c0b2367532690f8c4badc695edf8e04ab6a1e545` | Cargo registry either-1.18.0/LICENSE-MIT; Cargo registry itertools-0.14.0/LICENSE-MIT |
| [licenses/MIT-form_urlencoded.txt](licenses/MIT-form_urlencoded.txt) | `20c7855c364d57ea4c97889a5e8d98470a9952dade37bd9248b9a54431670e5e` | Cargo registry form_urlencoded-1.2.2/LICENSE-MIT; same rust-url permission text used for adblock parser.rs; Cargo registry form_urlencoded-1.2.2/LICENSE-MIT |
| [licenses/MIT-idna.txt](licenses/MIT-idna.txt) | `b38f11f6096706e6de553dabe2a7ed142d59b6fa8c97e290c67496154745cdd5` | Cargo registry idna-1.1.0/LICENSE-MIT; Cargo registry percent-encoding-2.3.2/LICENSE-MIT; Cargo registry url-2.5.8/LICENSE-MIT |
| [licenses/MIT-idna_adapter.txt](licenses/MIT-idna_adapter.txt) | `8b43ce8accd61e9d370b5ca9e9c4f953279b5c239926c62315b40e24df51b726` | Cargo registry idna_adapter-1.2.2/LICENSE-MIT |
| [licenses/MIT-itoa.txt](licenses/MIT-itoa.txt) | `23f18e03dc49df91622fe2a76176497404e46ced8a715d9d2b67a7446571cca3` | Cargo registry itoa-1.0.18/LICENSE-MIT; Cargo registry itoa-1.0.18/LICENSE-MIT; also used as shared MIT permission text; Cargo registry serde-1.0.229/LICENSE-MIT; Cargo registry serde_core-1.0.229/LICENSE-MIT; Cargo registry serde_json-1.0.151/LICENSE-MIT; Cargo registry thiserror-1.0.69/LICENSE-MIT; Cargo registry zmij-1.0.23/LICENSE-MIT |
| [licenses/MIT-precomputed-hash.txt](licenses/MIT-precomputed-hash.txt) | `7ca6700600dfa9c9497bf5556365067daa802c871ea78239f129309c7a2048f7` | Cargo registry precomputed-hash-0.1.1/LICENSE |
| [licenses/MIT-psl-types.txt](licenses/MIT-psl-types.txt) | `7b25e06666d3797292dbb4b1c3f5ba509ebe02fce102e1dca7ca81dd3cbfbeb7` | Cargo registry psl-types-2.0.11/LICENSE |
| [licenses/MIT-rustc-hash.txt](licenses/MIT-rustc-hash.txt) | `30fefc3a7d6a0041541858293bcbea2dde4caa4c0a5802f996a7f7e8c0085652` | Cargo registry rustc-hash-2.1.3/LICENSE-MIT |
| [licenses/MIT-smallvec.txt](licenses/MIT-smallvec.txt) | `0b28172679e0009b655da42797c03fd163a3379d5cfa67ba1f1655e974a2a1a9` | Cargo registry smallvec-1.16.1/LICENSE-MIT |
| [licenses/MIT-stable_deref_trait.txt](licenses/MIT-stable_deref_trait.txt) | `5e05b024f653a5ce199e77cbbbd42fb5553562ec714b819421ed0c3e552a75d7` | Cargo registry stable_deref_trait-1.2.1/LICENSE-MIT |
| [licenses/MIT-utf8_iter.txt](licenses/MIT-utf8_iter.txt) | `3fa4ca83dcc9237839b1bdeb2e6d16bdfb5ec0c5ce42b24694d8bbf0dcbef72c` | Cargo registry utf8_iter-1.0.4/LICENSE-MIT |
| [licenses/MPL-2.0.txt](licenses/MPL-2.0.txt) | `3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04` | Cargo registry adblock-0.13.3/LICENSE |
| [licenses/Swift-Runtime-Library-Exception.txt](licenses/Swift-Runtime-Library-Exception.txt) | `207d3946442fb2f9666877d710636678be876461aaf53d3410162b23797dbe7b` | Previous THIRD_PARTY_NOTICES.md, recorded transcription of https://www.swift.org/LICENSE.txt; Cursor.swift 7.11.0 references this exception |
| [licenses/Unicode-3.0.txt](licenses/Unicode-3.0.txt) | `f367c1b8e1aa262435251e442901da4607b4650e0e63a026f5044473ecfb90f2` | Cargo registry icu_collections-2.3.0/LICENSE; Cargo registry icu_locale_core-2.3.0/LICENSE; Cargo registry icu_normalizer-2.3.0/LICENSE; Cargo registry icu_normalizer_data-2.3.0/LICENSE; Cargo registry icu_properties-2.3.0/LICENSE; Cargo registry icu_properties_data-2.3.0/LICENSE; Cargo registry icu_provider-2.3.1/LICENSE; Cargo registry litemap-0.8.3/LICENSE; Cargo registry potential_utf-0.1.6/LICENSE; Cargo registry tinystr-0.8.4/LICENSE; Cargo registry writeable-0.6.4/LICENSE; Cargo registry yoke-0.8.3/LICENSE; Cargo registry zerofrom-0.1.8/LICENSE; Cargo registry zerotrie-0.2.5/LICENSE; Cargo registry zerovec-0.11.8/LICENSE |


## Downloaded at runtime (not distributed)

Only EasyList and EasyPrivacy source texts and
converted content rules are bundled. The following catalog entries contain
URLs and metadata only. Their list texts and derived rules/engines are
obtained and compiled on the user's machine, using the existing 24-hour
refresh cadence; they are not added to the repository or app bundle.
Rain's code remains MPL-2.0; downloading these lists does not relicense them.
Upstream notices in each downloaded text continue to apply.

| List | Publisher source | License |
|---|---|---|
| `ubo-filters` — uBlock filters | [Upstream list](https://ublockorigin.github.io/uAssets/filters/filters.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `ubo-badware` — uBlock badware | [Upstream list](https://ublockorigin.github.io/uAssets/filters/badware.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `ubo-privacy` — uBlock privacy | [Upstream list](https://ublockorigin.github.io/uAssets/filters/privacy.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `ubo-quick-fixes` — uBlock quick fixes | [Upstream list](https://ublockorigin.github.io/uAssets/filters/quick-fixes.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `ubo-unbreak` — uBlock unbreak | [Upstream list](https://ublockorigin.github.io/uAssets/filters/unbreak.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `brave-specific` — Brave specific | [Upstream list](https://raw.githubusercontent.com/brave/adblock-lists/master/brave-lists/brave-specific.txt) | [MPL-2.0](https://github.com/brave/adblock-lists/blob/master/LICENSE), Brave contributors |
| `brave-ios-specific` — Brave iOS specific | [Upstream list](https://raw.githubusercontent.com/brave/adblock-lists/master/brave-lists/brave-ios-specific.txt) | [MPL-2.0](https://github.com/brave/adblock-lists/blob/master/LICENSE), Brave contributors |
| `brave-unbreak` — Brave unbreak | [Upstream list](https://raw.githubusercontent.com/brave/adblock-lists/master/brave-unbreak.txt) | [MPL-2.0](https://github.com/brave/adblock-lists/blob/master/LICENSE), Brave contributors |
| `brave-firstparty` — Brave first-party | [Upstream list](https://raw.githubusercontent.com/brave/adblock-lists/master/brave-lists/brave-firstparty.txt) | [MPL-2.0](https://github.com/brave/adblock-lists/blob/master/LICENSE), Brave contributors |
| `easylist-cookie` — EasyList Cookie | [Upstream list](https://secure.fanboy.co.nz/fanboy-cookiemonster.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `ubo-annoyances` — uBlock annoyances | [Upstream list](https://ublockorigin.github.io/uAssets/filters/annoyances.txt) | [GPL-3.0](https://github.com/uBlockOrigin/uAssets/blob/master/LICENSE), uBlock Origin contributors |
| `ruadlist` — RU AdList | [Upstream list](https://easylist-downloads.adblockplus.org/advblock.txt) | [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/), RU AdList authors (as identified in the list header) |
| `easylist-germany` — EasyList Germany | [Upstream list](https://easylist.to/easylistgermany/easylistgermany.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `easylist-spanish` — EasyList Spanish | [Upstream list](https://easylist-downloads.adblockplus.org/easylistspanish.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `easylist-portuguese` — EasyList Portuguese | [Upstream list](https://easylist-downloads.adblockplus.org/easylistportuguese.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `easylist-italy` — EasyList Italy | [Upstream list](https://easylist-downloads.adblockplus.org/easylistitaly.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `easylist-dutch` — EasyList Dutch | [Upstream list](https://easylist-downloads.adblockplus.org/easylistdutch.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `easylist-french` — EasyList French | [Upstream list](https://easylist-downloads.adblockplus.org/liste_fr.txt) | [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/), EasyList and regional list authors; retain file-specific notices |
| `turkish` — EasyList Turkish | [Upstream list](https://raw.githubusercontent.com/easylist/easylist/master/easylisttr/easylisttr.txt) | [CC BY-SA 3.0 or GPL-3.0-or-later](https://easylist.to/pages/licence.html), EasyList and regional list authors; retain file-specific notices |
| `nordic` — Nordic | [Upstream list](https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt) | [Dandelicence 1.4](https://github.com/DandelionSprout/adfilt/blob/master/LICENSE.md), Dandelion Sprout; incorporated content retains its upstream terms |

Regional lists and EasyList Cookie have `defaultEnabled: false`; users can enable them explicitly.

