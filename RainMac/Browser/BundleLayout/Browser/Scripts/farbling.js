// Copyright (c) 2022 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS FarblingProtectionScript.js, with session-seeded
// canvas / AudioBuffer / WebGL noise as specified for Rain Shields.

"use strict";

(function() {
  var rainWrap = $<native_helper>;
  if (!window.__rain__) {
    return;
  }
  if (window.__rainFarbling) {
    return;
  }
  Object.defineProperty(window, "__rainFarbling", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: true
  });

  var payload = $<payload>;
  if (!payload || payload.fingerprinting === "off") {
    return;
  }

  window.__rain__.execute(function() {
    var args = payload.farbling || {};
    var seed = (args.seed >>> 0) || 1;

    function rngFor(start) {
      var a = start | 0;
      return function() {
        a = Math.imul(a ^ a >>> 16, 0x7feb352d);
        a = Math.imul(a ^ a >>> 15, 0x846ca68b);
        a = (a ^ a >>> 16) >>> 0;
        return a / 4294967296;
      };
    }

    // 1. Farble audio
    // Adds slight randomization when reading data for audio files
    // Randomization is determined by the fudge factor
    var farbleAudio = function(fudgeFactor) {
      if (window.AudioBuffer === undefined) { return; }

      var farbleArrayData = function(destination) {
        for (var index in destination) {
          destination[index] = destination[index] * fudgeFactor;
        }
      };

      var structuresToFarble = [
        [window.AnalyserNode, "getFloatFrequencyData"],
        [window.AnalyserNode, "getByteFrequencyData"],
        [window.AnalyserNode, "getByteTimeDomainData"],
        [window.AnalyserNode, "getFloatTimeDomainData"]
      ];

      structuresToFarble.forEach(function(pair) {
        var structure = pair[0];
        var methodName = pair[1];
        if (!structure || !structure.prototype) return;
        var origImplementation = structure.prototype[methodName];
        if (!origImplementation) return;
        structure.prototype[methodName] = rainWrap(function() {
          origImplementation.apply(this, arguments);
          farbleArrayData(arguments[0]);
        }, origImplementation);
      });

      if (AudioBuffer.prototype.getChannelData) {
        var origChannel = AudioBuffer.prototype.getChannelData;
        AudioBuffer.prototype.getChannelData = rainWrap(function() {
          var data = origChannel.apply(this, arguments);
          try {
            var rand = rngFor(seed);
            var n = Math.min(8, data.length);
            for (var k = 0; k < n; k++) {
              data[k] = data[k] * (0.99 + rand() * 0.01);
            }
          } catch (e) {}
          return data;
        }, origChannel);
      }
    };

    // 2. Farble plugin data
    var farblePlugins = function(fakePluginData) {
      if (!fakePluginData || fakePluginData.length === 0) {
        return;
      }
      var makeFakeMimeType = function(fakeData) {
        return Object.create(window.MimeType.prototype, {
          suffixes: { value: fakeData.suffixes },
          type: { value: fakeData.type },
          description: { value: fakeData.description }
        });
      };

      var makeFakePlugin = function(pluginData) {
        var newPlugin = Object.create(window.Plugin.prototype, {
          description: { value: pluginData.description },
          name: { value: pluginData.name },
          filename: { value: pluginData.filename },
          length: { value: pluginData.mimeTypes.length }
        });

        for (var index = 0; index < pluginData.mimeTypes.length; index++) {
          var mimeType = pluginData.mimeTypes[index];
          var newMimeType = makeFakeMimeType(mimeType);
          newPlugin[index] = newMimeType;
          newPlugin[newMimeType.type] = newMimeType;
          Object.defineProperty(newMimeType, "enabledPlugin", { value: newPlugin });
        }

        newPlugin.item = function(index) {
          return newPlugin[index];
        };
        return newPlugin;
      };

      if (window.navigator.plugins !== undefined) {
        var plugins = window.navigator.plugins;
        var originalPluginsLength = plugins.length;
        var pluginsPrototype = Object.getPrototypeOf(window.navigator.plugins);
        var fakePlugins = fakePluginData.map(makeFakePlugin);

        fakePlugins.forEach(function(newPlugin, index) {
          var pluginPosition = originalPluginsLength + index;
          pluginsPrototype[pluginPosition] = newPlugin;
          pluginsPrototype[newPlugin.name] = newPlugin;
        });

        var originalItem = window.navigator.plugins.item;
        pluginsPrototype.item = rainWrap(function(index) {
          if (index < originalPluginsLength) {
            return originalItem.apply(this, arguments);
          }
          return fakePlugins[index - originalPluginsLength];
        }, originalItem);

        var originalNamedItem = window.navigator.plugins.namedItem;
        pluginsPrototype.namedItem = rainWrap(function(name) {
          var namedPlugin = originalNamedItem.apply(this, arguments);
          if (namedPlugin) { return namedPlugin; }
          return fakePlugins.find(function(plugin) { return plugin.name === name; });
        }, originalNamedItem);

        // Stays a getter, as on the platform, and prints as the native one.
        var lengthDescriptor = Object.getOwnPropertyDescriptor(pluginsPrototype, "length");
        var totalPlugins = originalPluginsLength + fakePlugins.length;
        if (lengthDescriptor && typeof lengthDescriptor.get === "function") {
          Object.defineProperty(pluginsPrototype, "length", {
            configurable: lengthDescriptor.configurable,
            enumerable: lengthDescriptor.enumerable,
            get: rainWrap(function() { return totalPlugins; }, lengthDescriptor.get)
          });
        } else {
          Object.defineProperty(pluginsPrototype, "length", { value: totalPlugins });
        }
      }
    };

    // 3. Farble speech synthesizer
    var farbleVoices = function(fakeVoiceName, randomVoiceIndexScale) {
      if (window.SpeechSynthesisUtterance === undefined) { return; }
      var makeFakeVoiceFromVoice = function(voice) {
        return Object.create(Object.getPrototypeOf(voice), {
          name: { value: fakeVoiceName },
          voiceURI: { value: voice.voiceURI },
          lang: { value: voice.lang },
          localService: { value: voice.localService },
          default: { value: false }
        });
      };

      var originalVoice;
      var fakeVoice;
      var passedFakeVoice;
      var descriptor = Object.getOwnPropertyDescriptor(SpeechSynthesisUtterance.prototype, "voice");
      if (descriptor && descriptor.get && descriptor.set) {
        Object.defineProperty(SpeechSynthesisUtterance.prototype, "voice", {
          get: rainWrap(function() {
            if (!passedFakeVoice) {
              return descriptor.get.apply(this, arguments);
            }
            return passedFakeVoice;
          }, descriptor.get),
          set: rainWrap(function(passedVoice) {
            if (passedVoice === fakeVoice && originalVoice !== undefined) {
              passedFakeVoice = passedVoice;
              descriptor.set.call(this, originalVoice);
            } else {
              passedFakeVoice = undefined;
              descriptor.set.apply(this, arguments);
            }
          }, descriptor.set)
        });
      }

      if (!window.speechSynthesis) { return; }
      var getVoices = window.speechSynthesis.getVoices;
      var getVoicesPrototype = Object.getPrototypeOf(window.speechSynthesis);
      getVoicesPrototype.getVoices = rainWrap(function() {
        var voices = getVoices.apply(this, arguments);
        if (fakeVoice === undefined) {
          var randomVoiceIndex = Math.round(randomVoiceIndexScale * voices.length);
          originalVoice = voices[randomVoiceIndex];
          fakeVoice = originalVoice ? makeFakeVoiceFromVoice(originalVoice) : undefined;
          if (fakeVoice !== undefined) {
            voices.push(fakeVoice);
          }
        } else {
          voices.push(fakeVoice);
        }
        return voices;
      }, getVoices);
    };

    // 4. Farble hardwareConcurrency
    var farbleHardwareConcurrency = function(randomHardwareIndexScale) {
      var hardwareConcurrency = window.navigator.hardwareConcurrency;
      if (hardwareConcurrency <= 2) { return; }
      var remaining = hardwareConcurrency - 2;
      var newRemaining = Math.round(remaining * randomHardwareIndexScale);
      Object.defineProperty(window.navigator, "hardwareConcurrency", {
        value: newRemaining + 2
      });
    };

    var farbleCanvas = function() {
      function mixBytes(bytes) {
        if (!bytes || !bytes.length) return;
        var rand = rngFor(seed);
        var n = Math.min(8, bytes.length);
        for (var i = 0; i < n; i++) {
          var offset = Math.floor(rand() * bytes.length) | 0;
          if ((offset % 4) === 3) offset = (offset + 1) % bytes.length;
          bytes[offset] = bytes[offset] ^ (Math.floor(rand() * 4) & 3);
        }
      }

      var origGetImageData = CanvasRenderingContext2D.prototype.getImageData;
      CanvasRenderingContext2D.prototype.getImageData = rainWrap(function() {
        var imageData = origGetImageData.apply(this, arguments);
        try { mixBytes(imageData.data); } catch (e) {}
        return imageData;
      }, origGetImageData);

      var origToDataURL = HTMLCanvasElement.prototype.toDataURL;
      HTMLCanvasElement.prototype.toDataURL = rainWrap(function() {
        try {
          var ctx = this.getContext("2d");
          if (ctx && this.width > 0 && this.height > 0) {
            var orig = origGetImageData.call(ctx, 0, 0, this.width, this.height);
            var copy = new Uint8ClampedArray(orig.data);
            mixBytes(copy);
            ctx.putImageData(new ImageData(copy, orig.width, orig.height), 0, 0);
            var result = origToDataURL.apply(this, arguments);
            ctx.putImageData(orig, 0, 0);
            return result;
          }
        } catch (e) {}
        return origToDataURL.apply(this, arguments);
      }, origToDataURL);
    };

    var farbleWebGL = function() {
      function wrap(proto) {
        if (!proto || !proto.getParameter) return;
        var orig = proto.getParameter;
        proto.getParameter = rainWrap(function(p) {
          var value = orig.apply(this, arguments);
          try {
            var UNMASKED_VENDOR = 0x9245;
            var UNMASKED_RENDERER = 0x9246;
            if (p === UNMASKED_VENDOR || p === UNMASKED_RENDERER) {
              return String(value) + " " + (seed % 97);
            }
          } catch (e) {}
          return value;
        }, orig);
      }
      if (window.WebGLRenderingContext) wrap(WebGLRenderingContext.prototype);
      if (window.WebGL2RenderingContext) wrap(WebGL2RenderingContext.prototype);
    };

    try {
      var fudgeFactor = args.fudgeFactor;
      if (typeof fudgeFactor !== "number" || !(fudgeFactor > 0)) {
        fudgeFactor = 0.99;
      }
      farbleAudio(fudgeFactor);
    } catch (error) {}

    try {
      farblePlugins(args.fakePluginData || []);
    } catch (error) {}

    try {
      farbleVoices(args.fakeVoiceName || "farbled-voice", args.randomVoiceIndexScale || 0.5);
    } catch (error) {}

    try {
      farbleHardwareConcurrency(args.randomHardwareIndexScale || 0.5);
    } catch (error) {}

    try {
      farbleCanvas();
    } catch (error) {}

    try {
      farbleWebGL();
    } catch (error) {}
  });
})();
