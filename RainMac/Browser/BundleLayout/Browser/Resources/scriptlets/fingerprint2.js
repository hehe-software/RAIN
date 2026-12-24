// name: fingerprint2
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var emptyHash = '00000000000000000000000000000000';
    function call(fn, args) {
      if (typeof fn !== 'function') return;
      try { setTimeout(function() { try { fn.apply(null, args); } catch (e) {} }, 1); }
      catch (e) { try { fn.apply(null, args); } catch (e2) {} }
    }
    function Fingerprint2() {}
    Fingerprint2.get = function(options, callback) {
      if (typeof options === 'function') callback = options;
      call(callback, [[]]);
    };
    Fingerprint2.getV18 = function(callback) { call(callback, [emptyHash]); };
    Fingerprint2.getPromise = function() { return Promise.resolve([]); };
    Fingerprint2.x64hash128 = function() { return emptyHash; };
    Fingerprint2.prototype.get = function(callback) { call(callback, [emptyHash, []]); };
    Fingerprint2.prototype.getPromise = function() { return Promise.resolve(emptyHash); };
    window.Fingerprint2 = Fingerprint2;
  } catch (e) {}
})();
