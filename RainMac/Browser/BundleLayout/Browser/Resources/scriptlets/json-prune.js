// name: json-prune
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var raw = "{{1}}";
    var need = "{{2}}";
    if (!raw || rainUnreplaced(raw)) return;
    function prune(obj) {
      return rainPrune(obj, raw, need);
    }
    var jp = JSON.parse;
    JSON.parse = rainWrap(function() { return prune(jp.apply(JSON, arguments)); }, jp);
    var rj = Response.prototype.json;
    Response.prototype.json = rainWrap(function() { return rj.apply(this, arguments).then(prune); }, rj);
  } catch (e) {}
})();
