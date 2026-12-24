// name: trusted-suppress-native-method
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var signature = "{{2}}";
    var third = "{{3}}";
    var fourth = "{{4}}";
    if (!chain || rainUnreplaced(chain) || !signature || rainUnreplaced(signature)) return;
    if (rainUnreplaced(third)) third = '';
    if (rainUnreplaced(fourth)) fourth = '';
    var how = 'abort';
    var stackNeedle = '';
    if (third === 'how') how = fourth || 'abort';
    else if (third === 'stack') stackNeedle = fourth;
    else if (third === 'abort' || third === 'prevent' || third === 'debug') {
      how = third;
      stackNeedle = fourth;
    } else if (third) {
      how = third;
      stackNeedle = fourth;
    }
    function asText(value) {
      if (typeof value === 'string') return value;
      if (value && typeof value === 'object' && typeof value.baseVal === 'string') return value.baseVal;
      return null;
    }
    function valueMatches(expected, actual) {
      if (expected === null) return actual === null;
      if (typeof expected === 'number' || typeof expected === 'boolean') return actual === expected;
      if (typeof expected === 'string') {
        var text = asText(actual);
        if (text == null) text = actual == null ? '' : String(actual);
        return text === expected || text.indexOf(expected) !== -1;
      }
      if (Array.isArray(expected)) {
        if (!Array.isArray(actual)) return false;
        for (var i = 0; i < expected.length; i++) {
          var found = false;
          for (var j = 0; j < actual.length; j++) {
            if (valueMatches(expected[i], actual[j])) { found = true; break; }
          }
          if (!found) return false;
        }
        return true;
      }
      if (expected && typeof expected === 'object') {
        if (!actual || typeof actual !== 'object') return false;
        var keys = Object.keys(expected);
        for (var k = 0; k < keys.length; k++) {
          if (!valueMatches(expected[keys[k]], actual[keys[k]])) return false;
        }
        return true;
      }
      return false;
    }
    function splitSig(text) {
      var parts = [];
      var buf = '';
      var depth = 0;
      var quote = null;
      var regex = false;
      for (var i = 0; i < text.length; i++) {
        var c = text.charAt(i);
        if (regex) {
          buf += c;
          if (c === '\\' && i + 1 < text.length) { buf += text.charAt(++i); continue; }
          if (c === '/') regex = false;
          continue;
        }
        if (quote) {
          buf += c;
          if (c === '\\' && i + 1 < text.length) { buf += text.charAt(++i); continue; }
          if (c === quote) quote = null;
          continue;
        }
        if (c === '"' || c === "'") { quote = c; buf += c; continue; }
        if (c === '{' || c === '[') { depth++; buf += c; continue; }
        if (c === '}' || c === ']') { depth--; buf += c; continue; }
        if (c === '/' && depth === 0) { regex = true; buf += c; continue; }
        if (c === '|' && depth === 0) { parts.push(buf); buf = ''; continue; }
        buf += c;
      }
      parts.push(buf);
      return parts;
    }
    function compile(token) {
      if (/^\s*$/.test(token)) return function() { return true; };
      var t = token.replace(/^\s+|\s+$/g, '');
      if (t === '""' || t === "''") return function(v) { return v === ''; };
      if (t.length >= 2 && (t.charAt(0) === '"' || t.charAt(0) === "'") && t.charAt(t.length - 1) === t.charAt(0)) {
        var inner = t.slice(1, -1);
        if (inner.charAt(0) === '/' && inner.lastIndexOf('/') > 0) {
          var reTest = rainValueTest(inner);
          return function(v) { return reTest(v == null ? '' : String(v)); };
        }
        return function(v) {
          var text = v == null ? '' : String(v);
          return text.indexOf(inner) !== -1;
        };
      }
      if (t.charAt(0) === '/' && t.lastIndexOf('/') > 0) {
        var direct = rainValueTest(t);
        return function(v) { return direct(v == null ? '' : String(v)); };
      }
      if (t === 'undefined') return function(v) { return v === undefined; };
      if (t === 'null') return function(v) { return v === null; };
      if (t === 'true') return function(v) { return v === true; };
      if (t === 'false') return function(v) { return v === false; };
      if (/^-?\d+(?:\.\d+)?$/.test(t)) {
        var n = Number(t);
        return function(v) { return v === n; };
      }
      if (t.charAt(0) === '{' || t.charAt(0) === '[') {
        try {
          var obj = JSON.parse(t);
          return function(v) { return valueMatches(obj, v); };
        } catch (e) { return function() { return false; }; }
      }
      return function(v) {
        var text = asText(v);
        if (text == null) text = v == null ? '' : String(v);
        return text.indexOf(t) !== -1;
      };
    }
    var matchers = splitSig(signature).map(compile);
    function stackOk() {
      if (!stackNeedle) return true;
      var neg = stackNeedle.charAt(0) === '!';
      var needle = neg ? stackNeedle.slice(1) : stackNeedle;
      var stack = '';
      try { stack = (new Error()).stack || ''; } catch (e) {}
      var hit = rainValueTest(needle)(stack);
      return neg ? !hit : hit;
    }
    var parts = chain.split('.');
    var owner = window;
    for (var i = 0; i < parts.length - 1; i++) {
      if (owner == null) return;
      owner = owner[parts[i]];
    }
    if (owner == null) return;
    var method = parts[parts.length - 1];
    var orig = owner[method];
    if (typeof orig !== 'function') return;
    var wrapped = rainWrap(function() {
      var matched = stackOk();
      if (matched) {
        for (var a = 0; a < matchers.length; a++) {
          var ok = false;
          try { ok = matchers[a](arguments[a]); } catch (e) { ok = false; }
          if (!ok) { matched = false; break; }
        }
      }
      if (!matched) return orig.apply(this, arguments);
      if (how === 'prevent') return undefined;
      if (how === 'debug') return orig.apply(this, arguments);
      throw new Error();
    }, orig);
    try {
      Object.defineProperty(owner, method, { configurable: true, writable: true, value: wrapped });
    } catch (e) {
      try { owner[method] = wrapped; } catch (e2) {}
    }
  } catch (e) {}
})();
