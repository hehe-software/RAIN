// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
    // Transform successful text responses while preserving response metadata.
    function rainTransformResponses(matches, transform) {
      var fetch = window.fetch;
      window.fetch = rainProxy(fetch, {
        apply: function(target, self, args) {
          return Reflect.apply(target, self, args).then(function(response) {
            if (!matches(rainRequestURL(args[0])) && !matches(response.url)) return response;
            return response.clone().text().then(function(text) {
              var output = transform(text);
              if (output === text) return response;
              var headers = new Headers(response.headers);
              headers.delete('content-length');
              headers.delete('content-encoding');
              var replacement = new Response(output, {
                status: response.status, statusText: response.statusText, headers: headers
              });
              ['url', 'type', 'redirected'].forEach(function(key) {
                Object.defineProperty(replacement, key, { value: response[key] });
              });
              return replacement;
            }).catch(function() { return response; });
          });
        }
      });
      var urls = new WeakMap();
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = rainProxy(open, {
        apply: function(target, self, args) {
          var result = Reflect.apply(target, self, args);
          urls.set(self, String(args[1]));
          return result;
        }
      });
      // Reading through native getters also covers synchronous XHR and reuse.
      ['response', 'responseText'].forEach(function(key) {
        var descriptor = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, key);
        if (!descriptor || !descriptor.get) return;
        Object.defineProperty(XMLHttpRequest.prototype, key, Object.assign({}, descriptor, {
          get: rainWrap(function() {
            var value = descriptor.get.call(this);
            if (this.readyState !== 4 || (this.responseType !== '' && this.responseType !== 'text') ||
                !matches(urls.get(this) || '')) return value;
            return typeof value === 'string' ? transform(value) : value;
          }, descriptor.get)
        }));
      });
    }
