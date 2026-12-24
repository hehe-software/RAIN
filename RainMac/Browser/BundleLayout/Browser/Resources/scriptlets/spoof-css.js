// name: spoof-css
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selector = "{{1}}";
    if (!selector || rainUnreplaced(selector)) return;
    var args = ["{{2}}", "{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}", "{{10}}", "{{11}}"];
    var values = Object.create(null);
    function cssName(name) { return name.replace(/[A-Z]/g, function(c) { return '-' + c.toLowerCase(); }); }
    for (var i = 0; i + 1 < args.length; i += 2) {
      if (rainUnreplaced(args[i]) || rainUnreplaced(args[i + 1])) break;
      if (args[i] === 'debug' || args[i] === 'log') continue;
      var value = args[i + 1];
      // Computed values may be copied back into a live style by page code.
      // Exclude all functions, escapes, comments, strings and declaration syntax,
      // rather than permitting obfuscated URL functions through a keyword check.
      if (/(?:url\s*\(|image-set\s*\(|expression\s*\(|@import)/i.test(value) ||
          !/^[a-z0-9#%.,+\s-]*$/i.test(value)) continue;
      values[cssName(args[i])] = value;
    }
    function selected(element) {
      try { return element instanceof Element && element.matches(selector); } catch (e) { return false; }
    }
    window.getComputedStyle = rainProxy(window.getComputedStyle, {
      apply: function(target, self, args) {
        var style = Reflect.apply(target, self, args);
        if (!selected(args[0])) return style;
        return new Proxy(style, {
          get: function(object, key) {
            if (key === 'getPropertyValue') return function(name) {
              var normalized = cssName(String(name));
              return rainOwn(values, normalized) ? values[normalized] : object.getPropertyValue(name);
            };
            if (typeof key === 'string' && rainOwn(values, cssName(key))) return values[cssName(key)];
            var value = Reflect.get(object, key, object);
            return typeof value === 'function' ? value.bind(object) : value;
          }
        });
      }
    });
    Element.prototype.getBoundingClientRect = rainProxy(Element.prototype.getBoundingClientRect, {
      apply: function(target, self, args) {
        var rect = Reflect.apply(target, self, args);
        if (!selected(self)) return rect;
        var width = parseFloat(values.width), height = parseFloat(values.height);
        return new DOMRect(rect.x, rect.y, Number.isFinite(width) ? width : rect.width,
                           Number.isFinite(height) ? height : rect.height);
      }
    });
  } catch (e) {}
})();
