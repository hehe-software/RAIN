// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
/* Accepted residual risks: fields slotted into a closed shadow root behind an
 * opaque wrapper, and same-origin iframes hidden with filter: opacity(0), can
 * evade the visibility guards. Typing into closed-shadow-root password fields
 * does not mark the page sensitive. Rain fills only after explicit user action
 * on a focused field plus device-owner authentication; a page hosting these
 * fields can also read its visible fields. Never filling cross-origin frames
 * remains the hard boundary.
 */
(() => {
  if (globalThis.rainPasswordPage) return;
  const documentID = [...crypto.getRandomValues(new Uint8Array(16))].map(b => b.toString(16).padStart(2, '0')).join('');
  let target = null;
  let serial = 0;
  const watched = new Set();
  const edited = new WeakSet();
  let generated = null;
  let generatedTimer;
  let submissionField = null;
  let submissionIntent = null;
  let hadFilled = false;
  const composedParent = node => node.assignedSlot || node.parentElement || node.getRootNode()?.host;
  const eventTarget = event => event.composedPath()[0];
  function activeElement() {
    let active = document.activeElement;
    while (active?.shadowRoot?.activeElement) active = active.shadowRoot.activeElement;
    return active;
  }
  function inputs(root = document) {
    return [...root.querySelectorAll('input'), ...[...root.querySelectorAll('*')]
      .filter(e => e.shadowRoot).flatMap(e => inputs(e.shadowRoot))];
  }
  function hitAt(doc, x, y) {
    let hit = doc.elementFromPoint(x, y);
    while (hit?.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  }
  function visibleElement(e, point = null) {
    if (!e?.isConnected) return false;
    const doc = e.ownerDocument, owner = doc.defaultView, r = e.getBoundingClientRect();
    let left = Math.max(r.left, 0), top = Math.max(r.top, 0);
    let right = Math.min(r.right, owner.innerWidth), bottom = Math.min(r.bottom, owner.innerHeight);
    let opacity = 1;
    for (let node = e; node; node = composedParent(node)) {
      const style = owner.getComputedStyle(node);
      opacity *= Number(style.opacity);
      if (node.getAttribute('aria-hidden') === 'true' || opacity <= 0.1 ||
          style.visibility !== 'visible' || style.display === 'none' || style.contentVisibility === 'hidden') return false;
      if (node !== e) {
        const clip = node.getBoundingClientRect();
        if (/(hidden|clip|scroll|auto)/.test(style.overflowX)) { left = Math.max(left, clip.left); right = Math.min(right, clip.right); }
        if (/(hidden|clip|scroll|auto)/.test(style.overflowY)) { top = Math.max(top, clip.top); bottom = Math.min(bottom, clip.bottom); }
      }
    }
    if (right - left < 1 || bottom - top < 1) return false;
    const x = point?.x ?? (left + right) / 2, y = point?.y ?? (top + bottom) / 2;
    if (x < left || x >= right || y < top || y >= bottom) return false;
    const hit = hitAt(doc, x, y);
    return hit === e;
  }
  const visible = e => e instanceof HTMLInputElement && !e.disabled && !e.readOnly && visibleElement(e);
  function fillAllowed(field = null) {
    try {
      if (location.origin !== top.location.origin) return false;
      const r = field?.getBoundingClientRect();
      let point = r ? {x:(Math.max(0, r.left) + Math.min(innerWidth, r.right)) / 2,
                       y:(Math.max(0, r.top) + Math.min(innerHeight, r.bottom)) / 2} : null;
      for (let owner = window; owner !== owner.top; owner = owner.parent) {
        const frame = owner.frameElement;
        if (!frame) return false;
        if (point) {
          const bounds = frame.getBoundingClientRect();
          point = {x:bounds.x + (point.x + frame.clientLeft) * (frame.offsetWidth ? bounds.width / frame.offsetWidth : 1),
                   y:bounds.y + (point.y + frame.clientTop) * (frame.offsetHeight ? bounds.height / frame.offsetHeight : 1)};
        }
        if (!visibleElement(frame, point)) return false;
      }
      return true;
    } catch (_) { return false; }
  }
  // Among several password fields, one that isn't the account's password: the answer to a
  // security question, a card or one-time code. Told by its token or name, or by the question's
  // menu right before it, which works in any language.
  const answerName = /answer|security.?q|secret.?q/i;
  function otherSecret(e, fields) {
    if (tokens(e).some(t => t === 'one-time-code' || t.startsWith('cc-'))) return true;
    if (tokens(e).some(t => t === 'new-password' || t === 'current-password')) return false;
    if ([e.name, e.id].some(text => answerName.test(text) || codeName(text))) return true;
    const earlier = fields.slice(0, fields.indexOf(e)).reverse().find(f => f.type === 'password' && rendered(f));
    const scope = e.form || e.getRootNode();
    return !!earlier && [...scope.querySelectorAll('select')].some(menu => menu.form === e.form && rendered(menu) &&
      earlier.compareDocumentPosition(menu) & Node.DOCUMENT_POSITION_FOLLOWING &&
      menu.compareDocumentPosition(e) & Node.DOCUMENT_POSITION_FOLLOWING);
  }
  // The password in use, on a form that changes it: a new one never goes there.
  const currentPassword = e => tokens(e).includes('current-password') ||
    [e.name, e.id].some(text => nameParts(text).some(part => ['old', 'current', 'existing'].includes(part)));
  function group(field, forSubmit = false) {
    if (!(field instanceof HTMLInputElement)) return null;
    const scope = field.form || field.getRootNode();
    const fields = [...scope.querySelectorAll('input')].filter(e => e.form === field.form);
    const all = fields.filter(e => e.type === 'password');
    // Only the passwords laid out on the page, and none that is another secret: a checkout keeps
    // its hidden sign-in form, and asks a security question whose answer is typed as a password,
    // in the same form as the new password. A form with none laid out keeps them all, as before.
    const shown = all.filter(e => e === field || rendered(e));
    const passwords = all.length < 2 ? all
      : (shown.some(rendered) ? shown : all).filter(e => !otherSecret(e, fields));
    if (!passwords.length) return null;
    const password = (forSubmit && passwords.find(e => e.autocomplete === 'new-password')) || (passwords.includes(field) ? field : passwords[0]);
    const username = fields.slice(0, fields.indexOf(password)).reverse()
      .find(e => e.type === 'text' || e.type === 'email');
    if (!username && !passwords.some(e => e.autocomplete === 'new-password') && passwords.length < 2) return null;
    if (field !== username && !passwords.includes(field)) return null;
    return {username, password, passwords, isNew: password.autocomplete === 'new-password' || (passwords.length > 1 && !currentPassword(password))};
  }
  // Sign-ins that ask for the email first: the email step has no password field, and the
  // password step hides the email or has none. Focus, fill and locate use this; saving keeps
  // `group`; a lone password field is offered to save only once its sign-in went through (D3).
  const tokens = e => (e.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/).filter(Boolean);
  // Laid out at all, wherever it is: sites keep a hidden, zero-size password field next to
  // the email step (a large sign-in page does), which must not count as the form's password.
  const rendered = e => {
    if (e.hidden || e.getAttribute('aria-hidden') === 'true') return false;
    const r = e.getBoundingClientRect(), style = getComputedStyle(e);
    return r.width >= 1 && r.height >= 1 && style.display !== 'none' && style.visibility === 'visible';
  };
  const textLike = e => ['text', 'email', 'tel'].includes(e.type);
  // Not a sign-in password: new passwords, one-time and card codes, PINs. Names are read by
  // whole parts ("verificationCode", "otp_code"), so a "passcode" field stays a password.
  const codeParts = new Set(['otp', 'pin', 'code', 'cvv', 'cvc', 'csc', 'token', '2fa', 'mfa']);
  const nameParts = text => String(text || '').replace(/([a-z0-9])([A-Z])/g, '$1 $2').toLowerCase().split(/[^a-z0-9]+/);
  const codeName = text => nameParts(text).some(part => codeParts.has(part));
  const signInPassword = e => e.type === 'password' &&
    !tokens(e).some(t => t === 'new-password' || t === 'one-time-code' || t.startsWith('cc-')) &&
    e.inputMode !== 'numeric' && !(e.maxLength > 0 && e.maxLength <= 8) &&
    !codeName(e.name) && !codeName(e.id);
  function step(field) {
    if (!(field instanceof HTMLInputElement)) return null;
    const scope = field.form || field.getRootNode();
    const fields = [...scope.querySelectorAll('input')].filter(e => e.form === field.form);
    const passwords = fields.filter(e => e.type === 'password' && rendered(e));
    if (field.type === 'password') {
      if (!signInPassword(field) || passwords.length !== 1 || passwords[0] !== field) return null;
      // Shown means the person can see it and type in it. A username kept for password managers
      // off-screen or transparent is laid out but not shown, and must not hide the step.
      const shownUsername = fields.slice(0, fields.indexOf(field)).some(e => textLike(e) && visible(e));
      return shownUsername ? null : 'password';
    }
    if (passwords.length || !['text', 'email'].includes(field.type)) return null;
    // The email step is the form's one text field: a box among others (a newsletter or
    // contact form, a checkout) isn't a sign-in. Laid out rather than shown, on purpose: the
    // focused field itself may still be fading in.
    if (fields.filter(e => textLike(e) && rendered(e)).length !== 1) return null;
    const t = tokens(field);
    if (t.includes('off') && !t.includes('username')) return null;
    return marked(field) ? 'username' : null;
  }
  // Marked as a username or email: autocomplete tokens, type=email, or a name or id such as
  // identifier, login or loginfmt.
  const usernameName = /^(user(name)?|login|email|identifier|loginfmt)$/i;
  const marked = e => e.type === 'email' || tokens(e).some(t => t === 'username' || t === 'email') ||
    usernameName.test(e.name) || usernameName.test(e.id);
  // The username a password step already holds (a hidden email field), to list it first.
  function heldUsername(field) {
    const scope = field.form || field.getRootNode();
    const fields = [...scope.querySelectorAll('input')].filter(e => e.form === field.form);
    const before = fields.slice(0, fields.indexOf(field)).reverse().find(e => textLike(e) && e.value);
    return before ? String(before.value).slice(0, 256) : '';
  }
  const post = body => window.webkit.messageHandlers.rainPasswords.postMessage({documentID, ...body});
  // Saving a multi-step sign-in. The email step's address is passed on when it's sent. The password
  // step's typed password is passed on when it's sent, and confirmed only once the page leaves
  // within 10 s, or the field goes away and no password step comes back for 2 s, still holding
  // that password and not marked invalid; the app pairs and offers it (`mac-password-steps` D3).
  let emailStep = null, passwordStep = null, sentStep = null, sentWatch = null;
  const stepWindow = 10000, settleTime = 2000;
  const overlaps = (a, b) => {
    const r = a.getBoundingClientRect(), f = b.getBoundingClientRect();
    return r.left < f.right && r.right > f.left && r.top < f.bottom && r.bottom > f.top;
  };
  // Sends the password step: Enter, the field's own form's submit button, or a filled button, as
  // a page's main action is. A <button> outside a form is a submit button by default, so only the
  // form makes one count. Filled means a background at least half opaque: a text button's hover
  // or press shade isn't. Measured on Google's email step: Next is filled, Forgot email? and
  // Create account are text buttons; its password step is assumed alike. A control over the
  // field itself (clear, show password) never sends it.
  function filled(color) {
    const m = /^rgba?\((.*)\)$/.exec(color || '');
    if (!m) return false;
    const parts = m[1].split(/[\s,/]+/).filter(Boolean);
    if (parts.length < 4) return true;
    return parseFloat(parts[3]) / (parts[3].endsWith('%') ? 100 : 1) >= 0.5;
  }
  function sendsPassword(control, field) {
    if (control.disabled || overlaps(control, field)) return false;
    if ((control.type === 'submit' || control.type === 'image') && control.form && control.form === field.form) return true;
    return filled(getComputedStyle(control).backgroundColor);
  }
  // The username a password step keeps for password managers, saved with its password: a field
  // before it marked as a username or email, not any text box.
  function keptUsername(field) {
    const scope = field.form || field.getRootNode();
    const fields = [...scope.querySelectorAll('input')].filter(e => e.form === field.form);
    const before = fields.slice(0, fields.indexOf(field)).reverse().find(e => textLike(e) && marked(e) && e.value);
    // In a form, the username `group` pairs with it, as a submitted form's was before.
    const paired = before || (field.form ? group(field)?.username : null);
    return paired?.value ? String(paired.value).slice(0, 256) : '';
  }
  // Only an address the person typed, pasted or chose, in a frame Rain may fill.
  function sendEmail() {
    const field = emailStep;
    if (field?.isConnected && field.value && edited.has(field) && fillAllowed(field) && step(field) === 'username') {
      post({event:'step-username', username:String(field.value).slice(0, 256)});
    }
  }
  function sendPassword(field) {
    if (!field?.isConnected || !edited.has(field) || !field.value || step(field) !== 'password' || !fillAllowed(field)) return;
    clearInterval(sentWatch);
    sentStep = {field, password:field.value, at:Date.now(), gone:0};
    post({event:'step-submit', username:keptUsername(field), password:field.value});
    // A wrong password stays on the page, marked invalid, or is typed again. A field removed or
    // hidden (a single-page sign-in going on to its next step) counts once no password step has
    // come back for 2 s; one that comes back (an error re-drawn, a spinner) ends it.
    sentWatch = setInterval(() => {
      const sent = sentStep;
      if (!sent) clearInterval(sentWatch);
      else if (sent.gone) { if (stepShown()) cancelStep(); else if (Date.now() - sent.gone >= settleTime) stepLeft(); }
      else if (Date.now() - sent.at > stepWindow) cancelStep();
      else if (!sent.field.isConnected || !rendered(sent.field)) sent.gone = Date.now();
      else if (sent.field.getAttribute('aria-invalid') === 'true' || sent.field.value !== sent.password) cancelStep();
    }, 200);
  }
  const stepShown = () => inputs().some(p => p.type === 'password' && rendered(p) && signInPassword(p));
  // Every sent step ends in `step-left` or `step-cancel`, so the app's own check on the next
  // page only covers a message lost as the page goes.
  function cancelStep() {
    if (!sentStep) return;
    sentStep = null;
    clearInterval(sentWatch);
    post({event:'step-cancel'});
  }
  function stepLeft() {
    const sent = sentStep;
    if (!sent) return;
    if ((sent.gone || Date.now()) - sent.at > stepWindow || sent.field.value !== sent.password ||
        sent.field.getAttribute('aria-invalid') === 'true') { cancelStep(); return; }
    sentStep = null;
    clearInterval(sentWatch);
    post({event:'step-left'});
  }
  // A page often focuses its sign-in field while the form is still fading in, or before this
  // script is added at document end. No focusin follows once it shows, and a click on a field
  // that already has focus fires none either. So a sign-in field that keeps focus is looked at
  // every 150 ms for up to 4 s, and offered once it shows and stays put between two looks (a
  // card that slides in would otherwise get the suggestions placed off the field). A click on
  // it offers again (below).
  const lookEvery = 150, looks = 26;
  let waiting = null;
  const sameRect = (a, b) => !!a && !!b && ['x', 'y', 'width', 'height'].every(k => Math.abs(a[k] - b[k]) < 0.5);
  // A field inside a card that is still animating waits for two equal looks, even when it
  // was focused after this script started.
  const moving = e => {
    for (let node = e; node; node = composedParent(node)) {
      if (node.getAnimations?.().some(a => a.playState === 'running')) return true;
    }
    return false;
  };
  function lookAgain(field, look, last) {
    clearTimeout(waiting);
    waiting = look < looks ? setTimeout(() => {
      waiting = null;
      if (field === activeElement() && target?.field !== field) focus(field, {look: look + 1, last});
    }, lookEvery) : null;
  }
  function focus(field, {look = 0, last = null, again = false} = {}) {
    if (field instanceof HTMLInputElement && group(field)) submissionField = field;
    else if (!submissionField?.form || field.form !== submissionField.form) submissionField = null;
    const g = group(field);
    const login = g && visible(g.password) && (!g.username || visible(g.username));
    const kind = login ? null : step(field);
    if (kind === 'username') emailStep = field;
    if (kind === 'password') passwordStep = field;
    // A username still sliding or fading in shows in a moment: wait for the whole login rather
    // than offer the password alone.
    const settling = kind === 'password' && !!g?.username && rendered(g.username) && moving(g.username);
    const shown = !settling && fillAllowed(field) && !!(login || kind) && visible(field);
    const place = shown ? field.getBoundingClientRect() : null;
    if (!shown || (look > 0 ? !sameRect(place, last) : moving(field))) {
      target = null;
      if (look === 0) post({event: 'hide'});
      if (g || kind) lookAgain(field, look, place);
      return;
    }
    // A click on the field already offered keeps its offer, so the suggestions stay put, but
    // only while the field is the same kind of sign-in field it was.
    const isNew = login ? g.isNew : false;
    const keep = again && target?.field === field && target.step === kind && target.isNew === isNew;
    target = {field, form:field.form, serial: keep ? target.serial : ++serial, step: kind, isNew};
    const r = field.getBoundingClientRect();
    let x = r.x, y = r.y, width = r.width, height = r.height, owner = window;
    // Same-origin embedding offsets can be measured entirely in this isolated world.
    try {
      while(owner !== owner.top) {
        const frame = owner.frameElement;
        if(!frame) break;
        const bounds = frame.getBoundingClientRect();
        const sx = frame.offsetWidth ? bounds.width / frame.offsetWidth : 1;
        const sy = frame.offsetHeight ? bounds.height / frame.offsetHeight : 1;
        x = bounds.x + (x + frame.clientLeft) * sx;
        y = bounds.y + (y + frame.clientTop) * sy;
        width *= sx; height *= sy;
        owner = owner.parent;
      }
    } catch (_) { target = null; post({event:'hide'}); return; }
    post({event: 'focus', target: target.serial, kind: field.type === 'password' ? 'password' : 'username',
      step: kind, held: kind === 'password' ? heldUsername(field) : '',
      isNew, topCoordinates: owner === owner.top, rect: {x, y, width, height}});
  }
  function submit(event, form) {
    if (!event.isTrusted) return;
    const field = submissionField;
    const active = activeElement();
    if (!field?.isConnected || field.form !== form || !edited.has(field) ||
        (active !== field && (!form || active?.form !== form))) return;
    // A password step is saved only once its sign-in went through (`sendPassword`).
    if (step(field) === 'password') return;
    const g = group(field, true);
    if (!g || !g.password.value) return;
    const generatedMatch = !!generated && generated.form === form && generated.fields.includes(g.password) &&
      generated.fields.every(p => p.isConnected && p.form === form && p.value === generated.password);
    // A long sign-up form has scrolled Rain's own password out of view by the time it's sent.
    // Nobody has seen that password, so it is kept all the same.
    if (!visible(g.password) && !(generatedMatch && rendered(g.password))) return;
    watched.add(g.password);
    // A sign-up often asks for an address between the email and the password: the nearest field
    // marked as a username or email goes with the password, not the postcode.
    const before = g.isNew ? inputs(form || field.getRootNode()).filter(e => e.form === form &&
      g.password.compareDocumentPosition(e) & Node.DOCUMENT_POSITION_PRECEDING) : [];
    const username = before.reverse().find(e => textLike(e) && marked(e) && rendered(e) && e.value) || g.username;
    post({event:'submit', username:username?.value || '', password:g.password.value,
      isNew:g.isNew, generatedMatch});
  }
  document.addEventListener('focusin', e => focus(eventTarget(e)), true);
  // A click on the field that already has focus offers again, as a first focus does. A click
  // on anything else, such as a button laid over the field, closes the suggestions.
  document.addEventListener('mousedown', e => {
    if (!e.isTrusted || e.button !== 0) return;
    const field = eventTarget(e);
    if (field instanceof HTMLInputElement && field === activeElement()) focus(field, {again: true});
    else if (target && field !== target.field) { target = null; post({event: 'hide'}); }
  }, true);
  document.addEventListener('input', e => {
    const field = eventTarget(e);
    if (!(field instanceof HTMLInputElement)) return;
    if (e.isTrusted) edited.add(field);
    if (field.type === 'password') {
      post({event:'sensitive'});
      if (field.value) watched.add(field);
    }
  }, true);
  // requestSubmit() can produce an isTrusted submit event. It still needs a
  // trusted click or Enter from this form, rather than page-script intent.
  document.addEventListener('submit', e => {
    if (e.isTrusted && submissionIntent?.form === eventTarget(e) && !submissionIntent.reported) {
      submit(e, eventTarget(e)); submissionIntent.reported = true;
    }
  }, true);
  function trustedSubmission(e, form) {
    if (!e.isTrusted) return;
    const intent = {form, reported:true};
    submissionIntent = intent;
    submit(e, form);
    setTimeout(() => { if (submissionIntent === intent) submissionIntent = null; }, 0);
  }
  document.addEventListener('click', e => {
    if (!e.isTrusted) return;
    const b = eventTarget(e).closest?.('button,input[type=submit]');
    if (b && b.type === 'submit') trustedSubmission(e, b.form);
    const control = eventTarget(e).closest?.('button,input[type=submit],input[type=button],input[type=image],[role=button]');
    const link = eventTarget(e).closest?.('a[href]');
    // After a send, a link or a control that doesn't send the step (Forgot password?) means the
    // sign-in didn't go on by itself.
    if (sentStep && (link || (control && !sendsPassword(control, sentStep.field)))) cancelStep();
    if (!control || link) return;
    if (emailStep?.isConnected && !overlaps(control, emailStep)) sendEmail();
    if (passwordStep?.isConnected && sendsPassword(control, passwordStep)) sendPassword(passwordStep);
  }, true);
  document.addEventListener('keydown', e => {
    if (!e.isTrusted || e.key !== 'Enter' || e.isComposing) return;
    const field = eventTarget(e);
    if (field.type === 'password') trustedSubmission(e, field.form);
    if (field === emailStep) sendEmail();
    if (field instanceof HTMLInputElement && field.type === 'password') sendPassword(field);
  }, true);
  for(const p of document.querySelectorAll('input[type=password]')) if(p.value && group(p)) watched.add(p);
  new MutationObserver(() => {
    for(const p of watched) if(!p.isConnected) { watched.delete(p); if(p.value) post({event:'gone'}); }
  }).observe(document, {childList:true, subtree:true});
  for (const event of ['pagehide']) window.addEventListener(event, () => {
    stepLeft();
    generated = null; clearTimeout(generatedTimer); post({event:'departed'});
  }, true);
  window.addEventListener('pageshow', e => {
    if (e.persisted && (hadFilled || inputs().some(p => p.type === 'password' && p.value))) post({event:'sensitive'});
  }, true);
  // This window's own scroll or resize moves its fields (`moved`), and pagehide ends them
  // (`departed`, above). The app closes the suggestions only for the frame that holds them
  // or the main frame, so a hidden frame loading or leaving beside a sign-in doesn't.
  for (const event of ['scroll','resize']) window.addEventListener(event, () => post({event:'moved'}), true);
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
  function validTarget(doc, token, origin) {
    if (!fillAllowed(target?.field) || doc !== documentID || !target || target.serial !== token || location.origin !== origin ||
        !target.field.isConnected || target.field.form !== target.form) return false;
    const active = activeElement();
    const valid = active === target.field || (target.field.form && active?.form === target.field.form);
    if (!valid) { target = null; post({event:'hide'}); }
    return !!valid;
  }
  globalThis.rainPasswordPage = {
    validTarget,
    clearGenerated(doc) { if (doc === documentID) { generated = null; clearTimeout(generatedTimer); } },
    locate() {
      if (!fillAllowed()) return;
      const signIn = e => group(e) || step(e);
      const field = signIn(activeElement()) ? activeElement() : inputs().find(e => visible(e) && signIn(e));
      if(field) { field.focus(); focus(field); }
    },
    fill(doc, token, origin, username, password, generate) {
      if (!validTarget(doc, token, origin)) return false;
      if (target.step) {
        // One step of an email-first sign-in: only that step's field, and only if the page
        // still has the same shape as when the person chose.
        const field = target.field;
        if (generate || step(field) !== target.step || !visible(field) || !fillAllowed(field)) return false;
        if (target.step === 'password') {
          if (!password) return false;
          setter.call(field, password); watched.add(field); edited.add(field); hadFilled = true;
          post({event:'sensitive'});
        } else {
          setter.call(field, username); edited.add(field);
        }
        field.dispatchEvent(new Event('input', {bubbles:true}));
        field.dispatchEvent(new Event('change', {bubbles:true}));
        return true;
      }
      // Held here: the page's own callbacks run below, and one that moves focus replaces `target`.
      const anchor = target.field, form = anchor.form;
      const g = group(anchor); if(!g || (generate && !g.isNew)) return false;
      const valid = (field, passwordField) => field?.isConnected && field.form === form &&
        (!passwordField || field.type === 'password') && visible(field) && fillAllowed(field);
      const newFields = g.passwords.filter(p => p.autocomplete === 'new-password');
      const destinations = generate ? (newFields.length ? newFields : g.passwords.filter(p => !currentPassword(p))) : [g.password];
      // A confirmation below the fold is scrolled into view, and then has to pass like any field.
      const ready = p => {
        if (generate && p.isConnected && rendered(p) && !visible(p)) p.scrollIntoView({block:'nearest', behavior:'instant'});
        return valid(p, true);
      };
      // A strong password writes no username, so only the fields it goes to can refuse it.
      const canFillPassword = (generate || !g.username || valid(g.username, false)) &&
        destinations.length > 0 && destinations.every(ready);
      // Each field is written and announced before the next one. A page that draws its fields
      // from its own state (React) puts every other field back to that state on each input
      // event: with all the fields written first, the password's event wiped the username.
      const write = (field, value) => {
        setter.call(field, value); edited.add(field);
        field.dispatchEvent(new Event('input', {bubbles:true}));
        field.dispatchEvent(new Event('change', {bubbles:true}));
      };
      if (!generate && g.username && valid(g.username, false)) write(g.username, username);
      if (canFillPassword) {
        for (const p of destinations) {
          // Page callbacks have run since the checks above, so every password is checked again
          // right before it's written: a field hidden, moved or swapped by one gets nothing.
          if (!group(anchor)?.passwords.includes(p) || !ready(p)) return false;
          watched.add(p); hadFilled = true;
          post({event:'sensitive'});
          write(p, password);
        }
        if (generate) {
          generated = {form, fields:destinations.slice(), password};
          clearTimeout(generatedTimer);
          generatedTimer = setTimeout(() => { generated = null; }, 600000);
        }
      }
      if (!canFillPassword) return false;
      return true;
    }
  };
  // The page may have focused its sign-in field before this script was added. It is looked at
  // as a later look is (two equal looks, and no hide), and any other field is left alone, so a
  // frame loading late doesn't hide another frame's suggestions.
  const focused = activeElement();
  if (focused instanceof HTMLInputElement && (group(focused) || step(focused))) focus(focused, {look: 1});
})();
