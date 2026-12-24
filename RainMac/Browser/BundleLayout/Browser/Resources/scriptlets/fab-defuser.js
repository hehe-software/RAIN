// name: fab-defuser
// aliases: nofab
// uses: adblock-defuser
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    // Keep a template argument so the generator includes the shared helpers.
    var unused = "{{1}}";
    rainInstallAdblockDefuser('FuckAdBlock', 'fuckAdBlock');
    rainInstallAdblockDefuser('BlockAdBlock', 'blockAdBlock');
  } catch (e) {}
})();
