// name: trusted-replace-fetch-response
// aliases: trusted-rpfr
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
    var orig = window.fetch;
    window.fetch = rainWrap(function(input, init) {
      var ctx = rainFetchCtx(input, init);
      return orig.apply(this, arguments).then(function(res) {
        if (!rainMatchProps(match, ctx)) return res;
        return res.clone().text().then(function(text) {
          if (!rainIncludesOk(includes, text)) return res;
          var out = rainReplace(pattern, repl, text);
          if (out === text) return res;
          return new Response(out, {
            status: res.status,
            statusText: res.statusText,
            headers: res.headers
          });
        }).catch(function() { return res; });
      });
    }, orig);
  } catch (e) {}
})();
