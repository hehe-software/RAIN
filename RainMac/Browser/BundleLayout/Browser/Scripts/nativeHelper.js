(function() {
  // See nativeMask.js. Returns the function to install in place of `original`:
  // it has the original's name and length, no `prototype`, and prints as the original.
  // With `proxy` set, `impl` is a Proxy of `original` and is registered as it is
  // (a Proxy takes its name, length and other properties from its target).
  var toString = Function.prototype.toString;
  var apply = Reflect.apply;
  var define = Object.defineProperty;
  var token = "$<native_token>";
  return function(impl, original, proxy) {
    if (typeof impl !== "function" || typeof original !== "function") return impl;
    var replacement = impl;
    if (!proxy) {
      replacement = {
        f() {
          "use strict";
          return apply(impl, this, arguments);
        }
      }.f;
      try {
        // In the platform's order: length, then name.
        define(replacement, "length", { configurable: true, value: original.length });
        define(replacement, "name", { configurable: true, value: original.name });
      } catch (e) {}
    }
    try { apply(toString, token, [replacement, original]); } catch (e2) {}
    return replacement;
  };
})()
