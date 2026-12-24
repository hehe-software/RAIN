// name: json-edit-fetch-request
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
    function edit(text) {
      try {
        var obj = JSON.parse(text);
        if (!rainJPApply(obj, parsed, false)) return null;
        return JSON.stringify(obj);
      } catch (e) { return null; }
    }
    var orig = window.fetch;
    window.fetch = rainWrap(function(input, init) {
      var ctx = rainFetchCtx(input, init);
      if (!rainMatchProps(props, ctx)) return orig.apply(this, arguments);
      if (init && typeof init.body === 'string') {
        var edited = edit(init.body);
        if (edited == null) return orig.apply(this, arguments);
        var next = {};
        for (var key in init) next[key] = init[key];
        next.body = edited;
        return orig.call(this, input, next);
      }
      if (typeof Request !== 'undefined' && input instanceof Request) {
        var self = this;
        try {
          return input.clone().text().then(function(text) {
            var editedReq = edit(text);
            if (editedReq == null) return orig.call(self, input, init);
            try {
              return orig.call(self, new Request(input, { body: editedReq, headers: input.headers }), init);
            } catch (e) { return orig.call(self, input, init); }
          }, function() { return orig.call(self, input, init); });
        } catch (e) {
          return orig.apply(this, arguments);
        }
      }
      return orig.apply(this, arguments);
    }, orig);
  } catch (e) {}
})();
