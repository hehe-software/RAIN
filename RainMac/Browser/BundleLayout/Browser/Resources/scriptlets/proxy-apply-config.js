// name: proxy-apply-config
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var raw = "{{1}}";
    if (!raw || rainUnreplaced(raw)) return;
    var cfg;
    try { cfg = JSON.parse(raw); } catch (e) { return; }
    if (!cfg || typeof cfg !== 'object') return;
    // Read at call time by wrappers. skipToString means do not replace toString.
    var key = Symbol.for('rain.proxy-apply');
    // Ordinary configuration can only set the known boolean policy. Do not
    // retain arbitrary list strings (or page-provided fields) in the config.
    if (!rainOwn(cfg, 'skipToString') || typeof cfg.skipToString !== 'boolean') return;
    var next = { skipToString: cfg.skipToString };
    try {
      Object.defineProperty(window, key, {
        configurable: true,
        enumerable: false,
        writable: true,
        value: next
      });
    } catch (e) {}
  } catch (e) {}
})();
