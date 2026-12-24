// name: trusted-json-edit-fetch-response
// uses: jsonpath
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var query = "{{1}}";
    var va = ["{{2}}", "{{3}}", "{{4}}", "{{5}}", "{{6}}", "{{7}}"];
    if (!query || rainUnreplaced(query)) return;
    var parsed = rainJPParse(query, false);
    if (!parsed) return;
    var props = rainPropsString(va);
    var orig = window.fetch;
    window.fetch = rainWrap(function(input, init) {
      var ctx = rainFetchCtx(input, init);
      return orig.apply(this, arguments).then(function(res) {
        if (!rainMatchProps(props, ctx)) return res;
        return res.clone().json().then(function(j) {
          if (!rainJPApply(j, parsed, true)) return res;
          return new Response(JSON.stringify(j), {
            status: res.status,
            statusText: res.statusText,
            headers: res.headers
          });
        }).catch(function() { return res; });
      });
    }, orig);
  } catch (e) {}
})();
