// name: set-constant
// aliases: set
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var raw = "{{2}}";
    var extra = rainExtraArgs(["{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!chain || rainUnreplaced(chain)) return;
    if (rainUnreplaced(raw)) return;
    // Rain-authored untrusted token gate; filter arguments cannot enable JSON.
    var tokens = ['', 'undefined', 'false', 'true', 'null', "''", 'noopFunc', 'trueFunc', 'falseFunc', 'throwFunc', 'noopCallbackFunc', 'emptyArr', 'emptyObj', 'emptyStr', 'noopThisFunc', '[]', '{}', 'yes', 'no'];
    if (tokens.indexOf(raw) === -1 && !(/^-?\d+$/.test(raw) && Number(raw) >= -32767 && Number(raw) <= 32767)) return;
    var parsed = raw === 'yes' || raw === 'no' ? { ok: true, value: raw } :
      raw === 'noopThisFunc' ? { ok: true, value: function() { return this; } } : rainParseConstant(raw);
    if (!parsed.ok) return;
    var val = parsed.value;
    var asMode = extra.as;
    var inner = val;
    if (asMode === 'function') val = function() { return inner; };
    else if (asMode === 'callback') val = function() { return function() { return inner; }; };
    else if (asMode === 'resolved') val = Promise.resolve(inner);
    else if (asMode === 'rejected') val = Promise.reject(inner);
    var parts = chain.split('.');
    function isObject(v) { return v != null && (typeof v === 'object' || typeof v === 'function'); }
    // Several rules often share a root (ytInitialPlayerResponse.adPlacements, .playerAds,
    // .adSlots). Each trap chains to an accessor an earlier rule installed instead of
    // replacing it; replacing kept only the last rule (first-load ads, 2026-11-12). A value
    // the page assigns is kept as is; only objects are trapped further.
    function wrap(obj, i) {
      var p = parts[i];
      if (i === parts.length - 1) {
        try {
          Object.defineProperty(obj, p, {
            configurable: true,
            get: function() { return val; },
            set: function() {}
          });
        } catch (e) {
          try { obj[p] = val; } catch (e2) {}
        }
        return;
      }
      var prior = null;
      try { prior = Object.getOwnPropertyDescriptor(obj, p); } catch (e) {}
      if (prior && prior.configurable === false) {
        if (isObject(obj[p])) wrap(obj[p], i + 1);
        return;
      }
      var chained = prior && (prior.get || prior.set);
      var next = chained ? undefined : obj[p];
      function read(self) { return chained ? (prior.get ? prior.get.call(self) : undefined) : next; }
      try {
        Object.defineProperty(obj, p, {
          configurable: true,
          enumerable: prior ? prior.enumerable !== false : true,
          get: function() { return read(this); },
          set: function(v) {
            if (chained) { if (prior.set) prior.set.call(this, v); }
            else next = v;
            var current = read(this);
            if (isObject(current)) wrap(current, i + 1);
          }
        });
      } catch (e) {
        return;
      }
      var current = read(obj);
      if (isObject(current)) wrap(current, i + 1);
    }
    wrap(window, 0);
  } catch (e) {}
})();
