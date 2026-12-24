// name: trusted-replace-argument
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var posRaw = "{{2}}";
    var raw = "{{3}}";
    var extra = rainExtraArgs(["{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!chain || rainUnreplaced(chain)) return;
    if (!posRaw || rainUnreplaced(posRaw)) return;
    var replaceThis = posRaw === 'this';
    var posNum = replaceThis ? 0 : parseInt(posRaw, 10);
    if (!replaceThis && isNaN(posNum)) return;
    if (rainUnreplaced(raw)) raw = '';
    var replacer = null;
    var constVal;
    if (typeof raw === 'string' && raw.indexOf('repl:') === 0) {
      replacer = (function(s) {
        if (!s || s.charAt(0) !== '/') return null;
        var pattern = '';
        var i = 1;
        while (i < s.length) {
          var c = s.charAt(i);
          if (c === '\\' && i + 1 < s.length) { pattern += c + s.charAt(i + 1); i += 2; continue; }
          if (c === '/') break;
          pattern += c;
          i++;
        }
        if (i >= s.length || s.charAt(i) !== '/') return null;
        i++;
        var replacement = '';
        while (i < s.length) {
          var c2 = s.charAt(i);
          if (c2 === '\\' && i + 1 < s.length) {
            var n = s.charAt(i + 1);
            if (n === '/') { replacement += '/'; i += 2; continue; }
            replacement += c2 + n;
            i += 2;
            continue;
          }
          if (c2 === '/') break;
          replacement += c2;
          i++;
        }
        var flags = (i < s.length && s.charAt(i) === '/') ? s.slice(i + 1) : '';
        if (!/^[gimsuy]*$/.test(flags)) return null;
        try { return { re: new RegExp(pattern, flags), replacement: replacement }; }
        catch (e) { return null; }
      })(raw.slice(5));
      if (!replacer) return;
    } else if (typeof raw === 'string' && raw.indexOf('json:') === 0) {
      try { constVal = JSON.parse(raw.slice(5)); }
      catch (e) { return; }
    } else {
      var parsed = rainParseConstant(raw);
      if (!parsed.ok) return;
      constVal = parsed.value;
    }
    var condRaw = extra.condition;
    var condTest = (!condRaw || rainUnreplaced(condRaw))
      ? function() { return true; }
      : rainValueTest(condRaw);
    function asText(v) {
      if (typeof v === 'string') return v;
      if (v != null && typeof v === 'object' && typeof v.valueOf === 'function') {
        try {
          var inner = v.valueOf();
          if (typeof inner === 'string') return inner;
        } catch (e0) {}
      }
      return null;
    }
    var parts = chain.split('.');
    function patch(obj, name, orig) {
      if (typeof orig !== 'function') return;
      var wrapped = rainWrap(function() {
        var args = Array.prototype.slice.call(arguments);
        var thisArg = this;
        if (replaceThis) {
          if (!condTest(this)) return orig.apply(this, args);
          if (replacer) {
            var thisText = asText(this);
            if (thisText == null) return orig.apply(this, args);
            thisArg = thisText.replace(replacer.re, replacer.replacement);
          } else {
            thisArg = constVal;
          }
          return orig.apply(thisArg, args);
        }
        var idx = posNum;
        if (idx < 0) idx = args.length + idx;
        if (idx < 0 || idx >= args.length) return orig.apply(this, args);
        var before = args[idx];
        if (!condTest(before)) return orig.apply(this, args);
        if (replacer) {
          var argText = asText(before);
          if (argText == null) return orig.apply(this, args);
          args[idx] = argText.replace(replacer.re, replacer.replacement);
        } else {
          args[idx] = constVal;
        }
        return orig.apply(this, args);
      }, orig);
      try {
        Object.defineProperty(obj, name, { configurable: true, enumerable: true, writable: true, value: wrapped });
      } catch (e) {
        try { obj[name] = wrapped; } catch (e2) {}
      }
    }
    function trap(obj, key, onSet) {
      var cur = obj[key];
      try {
        Object.defineProperty(obj, key, {
          configurable: true,
          enumerable: true,
          get: function() { return cur; },
          set: function(v) {
            cur = v;
            onSet(v);
          }
        });
      } catch (e) {}
    }
    function walk(obj, i) {
      if (obj == null) return;
      var p = parts[i];
      var last = i === parts.length - 1;
      var next = obj[p];
      if (last) {
        if (typeof next === 'function') patch(obj, p, next);
        else trap(obj, p, function(v) { if (typeof v === 'function') patch(obj, p, v); });
        return;
      }
      if (next == null || (typeof next !== 'object' && typeof next !== 'function')) {
        trap(obj, p, function(v) {
          if (v && (typeof v === 'object' || typeof v === 'function')) walk(v, i + 1);
        });
        return;
      }
      walk(next, i + 1);
    }
    walk(window, 0);
  } catch (e) {}
})();
