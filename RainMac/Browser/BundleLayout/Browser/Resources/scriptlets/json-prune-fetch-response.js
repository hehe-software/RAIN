// name: json-prune-fetch-response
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
    var orig = window.fetch;
    window.fetch = rainWrap(function(input, init) {
      var ctx = rainFetchCtx(input, init);
      return orig.apply(this, arguments).then(function(res) {
        if (!rainMatchProps(props, ctx)) return res;
        return res.clone().json().then(function(j) {
          var pruned = rainPrune(j, raw, need);
          return new Response(JSON.stringify(pruned), {
            status: res.status,
            statusText: res.statusText,
            headers: res.headers
          });
        }).catch(function() { return res; });
      });
    }, orig);
  } catch (e) {}
})();
