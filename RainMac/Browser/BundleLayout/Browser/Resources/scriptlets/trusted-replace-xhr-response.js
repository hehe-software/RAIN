// name: trusted-replace-xhr-response
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var pattern = "{{1}}";
    var repl = "{{2}}";
    var match = "{{3}}";
    var extra = rainExtraArgs(["{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!pattern || rainUnreplaced(pattern)) return;
    if (rainUnreplaced(repl)) repl = '';
    if (rainUnreplaced(match)) match = '';
    var includes = extra.includes;
    var open = XMLHttpRequest.prototype.open;
    var send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = rainWrap(function(method, url, async) {
      this.__rainXhr = {
        method: method,
        url: url,
        async: async !== false
      };
      return open.apply(this, arguments);
    }, open);
    XMLHttpRequest.prototype.send = rainWrap(function() {
      this.addEventListener('readystatechange', function() {
        if (this.readyState !== 4) return;
        var ctx = this.__rainXhr || {};
        if (!rainMatchProps(match, ctx)) return;
        var text;
        try { text = this.responseText; } catch (e) { return; }
        if (!rainIncludesOk(includes, text)) return;
        var out = rainReplace(pattern, repl, text);
        Object.defineProperty(this, 'responseText', {
          configurable: true,
          get: function() { return out; }
        });
        Object.defineProperty(this, 'response', {
          configurable: true,
          get: function() { return out; }
        });
      }, true);
      return send.apply(this, arguments);
    }, send);
  } catch (e) {}
})();
