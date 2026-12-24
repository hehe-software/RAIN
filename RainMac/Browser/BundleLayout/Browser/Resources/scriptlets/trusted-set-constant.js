// name: trusted-set-constant
// aliases: trusted-set
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var raw = "{{2}}";
    var extra = rainExtraArgs(["{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!chain || rainUnreplaced(chain) || rainUnreplaced(raw)) return;
    // Explicit json: preserves the parsed value; only bare JSON uses the legacy value envelope.
    function parseTrusted(input) {
      var explicitJSON = input.indexOf('json:') === 0;
      var json = explicitJSON ? input.slice(5) : input;
      try {
        var value = JSON.parse(json);
        if (!explicitJSON && value && typeof value === 'object' && !Array.isArray(value) && rainOwn(value, 'value')) value = value.value;
        return { ok: true, value: value };
      } catch (e) {
        if (explicitJSON) return { ok: false };
      }
      var parsed = rainParseConstant(input);
      return parsed.ok ? parsed : { ok: true, value: String(input) };
    }
    var parsed = parseTrusted(raw);
    if (!parsed.ok) return;
    var val = parsed.value;
    var asMode = extra.as;
    var inner = val;
    if (asMode === 'function') val = function() { return inner; };
    else if (asMode === 'callback') val = function() { return function() { return inner; }; };
    else if (asMode === 'resolved') val = Promise.resolve(inner);
    else if (asMode === 'rejected') val = Promise.reject(inner);
    var parts = chain.split('.');
    function wrap(obj, i) {
      var p = parts[i];
      var last = i === parts.length - 1;
      if (last) {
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
      var next = obj[p];
      if (next == null || (typeof next !== 'object' && typeof next !== 'function')) next = {};
      try {
        Object.defineProperty(obj, p, {
          configurable: true,
          get: function() { return next; },
          set: function(v) {
            if (v && (typeof v === 'object' || typeof v === 'function')) next = v;
            else next = {};
            wrap(next, i + 1);
          }
        });
      } catch (e) {}
      wrap(next, i + 1);
    }
    wrap(window, 0);
  } catch (e) {}
})();
