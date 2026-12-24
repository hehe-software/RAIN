// name: trusted-edit-inbound-object
// uses: jsonpath
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var chain = "{{1}}";
    var posRaw = "{{2}}";
    var query = "{{3}}";
    if (!chain || rainUnreplaced(chain) || !query || rainUnreplaced(query)) return;
    var pos = rainUnreplaced(posRaw) || posRaw === '' ? 0 : parseInt(posRaw, 10);
    if (isNaN(pos)) return;
    var parsed = rainJPParse(query, false);
    if (!parsed) return;
    var target = rainJPResolveChain(chain);
    if (!target) return;
    var orig = target.owner[target.method];
    target.owner[target.method] = rainWrap(function() {
      try {
        var index = pos < 0 ? arguments.length + pos : pos;
        if (index >= 0 && index < arguments.length) rainJPApply(arguments[index], parsed, true);
      } catch (e) {}
      return orig.apply(this, arguments);
    }, orig);
  } catch (e) {}
})();
