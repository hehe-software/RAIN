// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
    // Rain-authored consent-value policy shared by ordinary storage and cookies.
    // Validation never coerces an arbitrary payload into an accepted value.
    function rainSafeItemValue(raw) {
      var value = String(raw);
      if (value.length >= 2 && value.charAt(0) === '"' && value.charAt(value.length - 1) === '"') value = value.slice(1, -1);
      var lower = value.toLowerCase();
      if (lower === 'emptyarr') return { value: '[]' };
      if (lower === 'emptyobj') return { value: '{}' };
      if (lower === '$remove$') return { remove: true };
      if (lower === "''" || lower === '""') return { value: '' };
      var words = 'undefined null true false t f yes no y n on off ok accept accepted reject rejected allow allowed deny denied disallow approved disapproved checked unchecked dismiss dismissed enable enabled disable disabled essential nonessential necessary required hide hidden forbidden forever all none functional granted done decline declined closed next mandatory agree disagree'.split(' ');
      if (lower === '' || lower === '{}' || lower === '[]' || words.indexOf(lower) !== -1) return { value: value };
      if (/^-?\d+$/.test(value) && Number(value) >= -32767 && Number(value) <= 32767) return { value: value };
      return null;
    }
