// name: trusted-prevent-fetch
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var spec = "{{1}}";
    var directive = "{{2}}";
    var responseSpec = "{{3}}";
    if (rainUnreplaced(spec)) return;
    if (rainUnreplaced(directive)) directive = '';
    var keys = { method: 1, mode: 1, credentials: 1, cache: 1, redirect: 1, referrer: 1, integrity: 1, keepalive: 1, url: 1 };
    function matches(ctx) {
      if (!spec || spec === '*' || spec === '') return true;
      var parts = String(spec).split(/\s+/).filter(Boolean);
      for (var i = 0; i < parts.length; i++) {
        var part = parts[i];
        var neg = false;
        if (part.charAt(0) === '!') { neg = true; part = part.slice(1); }
        var name = 'url';
        var value = part;
        var colon = part.indexOf(':');
        if (colon > 0 && keys[part.slice(0, colon)]) {
          name = part.slice(0, colon);
          value = part.slice(colon + 1);
        }
        var actual = ctx[name];
        var ok = actual != null && rainValueTest(value)(actual);
        if (neg) ok = !ok;
        if (!ok) return false;
      }
      return true;
    }
    function randomText(n) {
      var alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
      var out = '';
      for (var i = 0; i < n; i++) out += alphabet.charAt(Math.floor(Math.random() * alphabet.length));
      return out;
    }
    function bodyFor(token) {
      if (!token) return '';
      if (token === 'true') return randomText(10);
      if (token === 'emptyObj') return '{}';
      if (token === 'emptyArr') return '[]';
      if (token === 'emptyStr') return '';
      if (token.indexOf('length:') === 0) {
        var range = token.slice(7);
        var dash = range.indexOf('-');
        var min = 0;
        var max = 0;
        if (dash < 0) min = max = parseInt(range, 10);
        else if (dash === 0) { min = 0; max = parseInt(range.slice(1), 10); }
        else {
          min = parseInt(range.slice(0, dash), 10);
          max = range.slice(dash + 1) === '' ? min : parseInt(range.slice(dash + 1), 10);
        }
        if (isNaN(min) || isNaN(max) || min < 0 || max < 0 || min > 500000 || max > 500000) return '';
        if (max < min) { var swap = min; min = max; max = swap; }
        var count = min + Math.floor(Math.random() * (max - min + 1));
        return randomText(count);
      }
      if (token.indexOf('war:') === 0) return '';
      return token;
    }
    var orig = window.fetch;
    window.fetch = rainWrap(function(input, init) {
      var ctx = rainFetchCtx(input, init);
      if (!matches(ctx)) return orig.apply(this, arguments);
      var status = 200;
      var statusText = 'OK';
      var type = '';
      if (responseSpec && !rainUnreplaced(responseSpec) && responseSpec.charAt(0) === '{') {
        try {
          var extra = JSON.parse(responseSpec);
          if (extra && extra.statusText != null) statusText = String(extra.statusText);
          if (extra && (extra.ok === false || extra.ok === 'false')) status = 404;
          if (extra && extra.type) type = String(extra.type);
        } catch (e) {}
      }
      var payload = bodyFor(directive);
      var headers = {};
      if (payload.charAt(0) === '<') headers['content-type'] = 'text/xml;charset=UTF-8';
      else if (payload.charAt(0) === '{' || payload.charAt(0) === '[') headers['content-type'] = 'application/json';
      var response = new Response(payload, { status: status, statusText: statusText, headers: headers });
      if (type) {
        try { Object.defineProperty(response, 'type', { value: type }); } catch (e) {}
      }
      return Promise.resolve(response);
    }, orig);
  } catch (e) {}
})();
