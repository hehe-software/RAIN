// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
    function rainInstallAdblockDefuser(constructorName, instanceName) {
      function Defuser() { this._rainCallbacks = []; }
      Defuser.prototype.setOption = function() { return this; };
      Defuser.prototype.check = function() {
        var self = this;
        self._rainCallbacks.slice().forEach(function(callback) {
          queueMicrotask(function() { callback.call(self); });
        });
        return true;
      };
      Defuser.prototype.on = function(detected, callback) {
        if (!detected && typeof callback === 'function') {
          this._rainCallbacks.push(callback);
          var self = this;
          queueMicrotask(function() { callback.call(self); });
        }
        return this;
      };
      Defuser.prototype.onDetected = function(callback) { return this.on(true, callback); };
      Defuser.prototype.onNotDetected = function(callback) { return this.on(false, callback); };
      Defuser.prototype.emitEvent = function() { return this; };
      Defuser.prototype.clearEvent = function() { this._rainCallbacks = []; return this; };
      Defuser.prototype.debug = function() { return this; };
      var instance = new Defuser();
      [[constructorName, Defuser], [instanceName, instance]].forEach(function(pair) {
        try {
          Object.defineProperty(window, pair[0], {
            configurable: false, enumerable: true,
            get: function() { return pair[1]; }, set: function() {}
          });
        } catch (e) {}
      });
    }
