// name: bab-defuser
// aliases: nobab
// uses: adblock-defuser
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var unused = "{{1}}";
    rainInstallAdblockDefuser('BlockAdBlock', 'blockAdBlock');
    // Older packed detectors execute via eval rather than exposing an instance.
    // Require both detector-specific markers so ordinary eval remains intact.
    window.eval = rainProxy(window.eval, {
      apply: function(target, self, args) {
        var source = args[0];
        if (typeof source === 'string' && /blockadblock/i.test(source) &&
            /(?:bab_elementid|bab_content|babasbmsgx)/i.test(source)) return;
        return Reflect.apply(target, self, args);
      }
    });
  } catch (e) {}
})();
