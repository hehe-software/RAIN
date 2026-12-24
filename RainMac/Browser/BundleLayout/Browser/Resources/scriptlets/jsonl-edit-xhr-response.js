// name: jsonl-edit-xhr-response
// uses: jsonpath
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var query = "{{1}}";
    var va = ["{{2}}", "{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"];
    if (!query || rainUnreplaced(query)) return;
    var parsed = rainJPParse(query, false);
    if (!parsed) return;
    var props = rainPropsString(va);
    function edit(text) {
      var newline = text.indexOf('\r\n') >= 0 ? '\r\n' : '\n';
      var lines = String(text).split(/\r?\n/);
      var changed = false;
      for (var i = 0; i < lines.length; i++) {
        if (!lines[i]) continue;
        try {
          var obj = JSON.parse(lines[i]);
          if (rainJPApply(obj, parsed, false)) {
            lines[i] = JSON.stringify(obj);
            changed = true;
          }
        } catch (e) {}
      }
      return changed ? lines.join(newline) : null;
    }
    var open = XMLHttpRequest.prototype.open;
    var send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = rainWrap(function(method, url, async) {
      this.__rainXhr = { method: method, url: url, async: async !== false };
      return open.apply(this, arguments);
    }, open);
    XMLHttpRequest.prototype.send = rainWrap(function() {
      this.addEventListener('readystatechange', function() {
        if (this.readyState !== 4) return;
        if (!rainMatchProps(props, this.__rainXhr || {})) return;
        var text;
        try { text = this.responseText; } catch (e) { return; }
        var out = edit(text);
        if (out == null) return;
        try {
          Object.defineProperty(this, 'responseText', { configurable: true, get: function() { return out; } });
          Object.defineProperty(this, 'response', { configurable: true, get: function() { return out; } });
        } catch (e) {}
      }, true);
      return send.apply(this, arguments);
    }, send);
  } catch (e) {}
})();
