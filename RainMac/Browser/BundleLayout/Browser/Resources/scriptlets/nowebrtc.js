// name: nowebrtc
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var dummy = function() {};
    dummy.prototype = dummy;
    window.RTCPeerConnection = dummy;
    window.webkitRTCPeerConnection = dummy;
    window.RTCDataChannel = dummy;
    window.RTCSessionDescription = dummy;
  } catch (e) {}
})();
