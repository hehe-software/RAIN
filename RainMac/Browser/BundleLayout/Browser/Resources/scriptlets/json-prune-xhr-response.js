// name: json-prune-xhr-response
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var raw = "{{1}}";
    var need = "{{2}}";
    var va = ["{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"];
    if (!raw || rainUnreplaced(raw)) return;
    var props = rainPropsString(va);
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
        if (!rainMatchProps(props, ctx)) return;
        var text;
        try { text = this.responseText; } catch (e) { return; }
        try {
          var parsed = JSON.parse(text);
          var pruned = rainPrune(parsed, raw, need);
          var out = JSON.stringify(pruned);
          var type = this.responseType;
          Object.defineProperty(this, 'responseText', {
            configurable: true,
            get: function() { return out; }
          });
          Object.defineProperty(this, 'response', {
            configurable: true,
            get: function() { return type === 'json' ? pruned : out; }
          });
        } catch (e) {}
      }, true);
      return send.apply(this, arguments);
    }, send);
  } catch (e) {}
})();
