Reader dependencies are bundled locally and are not fetched during browsing.

- Mozilla Readability 0.6.0, tag commit `b81a8d97bfd5c6cc6dc2ba7c88eca9e696e62354`: https://github.com/mozilla/readability/tree/0.6.0
  Unmodified `Readability.js` and `Readability-readerable.js`. Apache 2.0, Copyright (c) 2010 Arc90 Inc. See Readability-LICENSE.md and Apache-2.0.txt.
- DOMPurify 3.3.0, tag commit `36d1fbcc4e3bf035a7306d86df841a4865d018c7`: https://github.com/cure53/DOMPurify/tree/3.3.0
  Unmodified `dist/purify.min.js`. Used under its Apache 2.0 option; see DOMPurify-LICENSE and Apache-2.0.txt.

Rain's extraction wrapper runs in a separate WKContentWorld, parses a document clone, sanitizes an explicit article tag/attribute allowlist, and limits the returned HTML. Rendering disables content JavaScript and supplies a restrictive CSP. The original browser document remains intact.

Bundled file SHA-256:

| File | SHA-256 |
| --- | --- |
| Readability.js | `34dcab3d0832d0019f02990eed6b6124e029e8c32b9f0c6f2550544ff8dff174` |
| Readability-readerable.js | `a98d28805804c1986ceed470678a3f409f150ee7f1d227f8c8239c005d21de65` |
| purify.min.js | `e7cb1db3d3bb7f1bbcdea1ca8377690d4002a952f781ba6e8831c8067edec8e0` |
