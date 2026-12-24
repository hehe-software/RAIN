// name: trusted-json-edit-xhr-request
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var path = "{{1}}";
    var raw = "{{2}}";
    if (!path || path.indexOf('{{') === 0) return;
    var value = raw;
    try { value = JSON.parse(raw); } catch (e) {}
    var send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = rainWrap(function(body) {
      if (typeof body === 'string') {
        try {
          var obj = JSON.parse(body);
          var ps = path.split('.'), cur = obj;
          for (var i = 0; i < ps.length - 1; i++) {
            if (!cur[ps[i]] || typeof cur[ps[i]] !== 'object') cur[ps[i]] = {};
            cur = cur[ps[i]];
          }
          cur[ps[ps.length - 1]] = value;
          body = JSON.stringify(obj);
        } catch (e) {}
      }
      return send.call(this, body);
    }, send);
  } catch (e) {}
})();
