// name: trusted-json-edit
// uses: jsonpath
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var query = "{{1}}";
    var extra = rainExtraArgs(["{{2}}", "{{3}}", "{{4}}", "{{5}}"]);
    if (!query || rainUnreplaced(query)) return;
    var parsed = rainJPParse(query, false);
    if (!parsed) return;
    var test = extra.matches ? rainValueTest(extra.matches) : null;
    var orig = JSON.parse;
    JSON.parse = rainWrap(function(text) {
      var result = orig.apply(this, arguments);
      try {
        if (!test || test(String(text))) rainJPApply(result, parsed, true);
      } catch (e) {}
      return result;
    }, orig);
  } catch (e) {}
})();
