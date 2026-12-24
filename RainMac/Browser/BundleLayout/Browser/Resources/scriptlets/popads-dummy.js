// name: popads-dummy
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    function api() {}
    api.pop = function() {};
    api.push = function() {};
    api.add = function() {};
    api.queue = [];
    window.PopAds = api;
    window.popns = {};
  } catch (e) {}
})();
