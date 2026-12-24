// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function () {
    'use strict';
    if (window.__rainSidebarMedia) return;
    const handler = window.webkit.messageHandlers['$<sidebar_handler>'];
    const token = '$<token>';
    function uniqueKey() {
        return Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, '0')).join('');
    }
    const documentKey = uniqueKey();
    const elements = new Map();
    const ids = new WeakMap();
    let documentID = null;
    let generation = 0;
    let running = false;
    let discovery = null;
    const gestures = ['pointerdown', 'keydown', 'touchstart'];
    let roots = new Map();
    const seen = new WeakSet();
    // Floating Videos (mac-floating-videos D3, V1 decisions): the one element this document
    // shows alone while its tab floats. Only native calls `float` and `unfloat`.
    let floating = null;
    const floatMarker = 'data-rain-float-' + uniqueKey().slice(0, 12);
    const events = ['play', 'playing', 'pause', 'volumechange', 'ended', 'emptied',
                    'enterpictureinpicture', 'leavepictureinpicture', 'loadedmetadata'];
    function report(element, event) {
        if (!running || documentID === null || !(element instanceof HTMLMediaElement)) return;
        let id = ids.get(element);
        if (!id) {
            // A page's own Picture in Picture request, or the user's right-click, may name a paused video.
            const starts = (event === 'play' || event === 'playing') && !element.paused && !element.ended;
            if (!starts && event !== 'floatrequest' && event !== 'contextmenu') return;
            if (elements.size >= 128) return;
            id = uniqueKey(); ids.set(element, id); elements.set(id, element);
        }
        handler.postMessage({
            token: token, document: documentID,
            key: documentKey + ':' + id, event: event,
            title: String(document.title || '').slice(0, 512),
            playing: !element.paused && !element.ended, muted: element.muted, volume: element.volume,
            video: element instanceof HTMLVideoElement
        }).catch(() => {});
        if ((event === 'ended' || event === 'emptied') && !(floating && floating.element === element)) {
            elements.delete(id); ids.delete(element);
        }
    }
    function onMedia(event) {
        if (!event.isTrusted || !(event.target instanceof HTMLMediaElement) || seen.has(event)) return;
        seen.add(event);
        report(event.target, event.type);
    }
    function bind(root) {
        if (roots.has(root)) return;
        for (const event of events) root.addEventListener(event, onMedia, true);
        const observer = new MutationObserver(mutations => {
            for (const mutation of mutations) {
                for (const node of mutation.addedNodes) {
                    if (node.nodeType === Node.ELEMENT_NODE) scan(node);
                }
            }
            prune();
            if (mutations.some(m => m.target === document.head || m.target.nodeName === 'TITLE' ||
                (m.target.parentElement && m.target.parentElement.nodeName === 'TITLE') || m.type === 'attributes')) {
                for (const element of elements.values()) report(element, 'title');
            }
        });
        observer.observe(root, {childList: true, subtree: true, characterData: true,
                               attributes: true, attributeFilter: ['disablepictureinpicture']});
        roots.set(root, observer);
        scan(root);
    }
    function inspect(element) {
        // Never traverse the user-agent media controls tree.
        if (element instanceof HTMLMediaElement) {
            if (!element.paused && !element.ended && !ids.has(element)) report(element, 'play');
        } else if (element.shadowRoot) bind(element.shadowRoot);
    }
    function scan(root) {
        if (root.nodeType === Node.ELEMENT_NODE) inspect(root);
        for (const element of root.querySelectorAll('*')) inspect(element);
    }
    function prune() {
        for (const [id, element] of elements) {
            if (!element.isConnected) {
                if (floating && floating.element === element) floatOff();
                report(element, 'removed'); elements.delete(id); ids.delete(element);
            }
        }
        for (const [root, observer] of roots) {
            if (root !== document && !root.host.isConnected) {
                observer.disconnect();
                for (const event of events) root.removeEventListener(event, onMedia, true);
                roots.delete(root);
            }
        }
    }
    window.__rainSidebarMedia = async function (key, action) {
        const prefix = documentKey + ':';
        if (!running || !key.startsWith(prefix)) return false;
        if (action === 'unfloat') { if (floating && floating.kind === 'video') floatOff(); return true; }
        const element = elements.get(key.slice(prefix.length));
        if (!element || !element.isConnected) return false;
        if (action === 'muteAll' || action === 'unmuteAll') {
            // Scan only DOM media in this isolated frame, never page-supplied targets.
            for (const root of roots.keys()) {
                for (const media of root.querySelectorAll('video, audio')) {
                    media.muted = action === 'muteAll';
                    if (action === 'unmuteAll' && media.volume === 0) media.volume = 1;
                }
            }
        } else if (action === 'play') await element.play();
        else if (action === 'pause') element.pause();
        else if (action === 'mute') element.muted = !element.muted;
        else if (action === 'floatable') return element instanceof HTMLVideoElement;
        else if (action === 'path') return framePath();
        else if (action === 'float') {
            if (!(element instanceof HTMLVideoElement)) return false;
            // A video in a frame of its own tells Rain where its frame sits, for the hosts above.
            const path = window.top === window ? [] : framePath();
            if (!path) return false;
            floatOn(element, 'video', null);
            return {width: element.videoWidth || 0, height: element.videoHeight || 0, path: path};
        } else if (action === 'entered') {
            // The float is up. Tell the page only if it asked (its promise waits for this).
            if (asked !== element || !floating || floating.element !== element) return false;
            asked = null;
            floating.told = true;
            tell(element, 'enter');
        } else if (action === 'refuse') {
            if (asked !== element) return false;
            asked = null;
            tell(element, 'refuse');
        } else if (action === 'floatState') {
            if (!floating || floating.element !== element) return {floating: false};
            return {floating: true, paused: element.paused, ended: element.ended, muted: element.muted,
                    currentTime: element.currentTime, width: element.videoWidth || 0, height: element.videoHeight || 0};
        } else return false;
        return true;
    };
    // The video-only presentation: the target fills the viewport, everything else is hidden.
    // One style element per root on the target's composed ancestor chain (the document and
    // each shadow root), so rules reach into open shadow trees; ancestors lose what would make
    // `position: fixed` resolve against them. Inline `!important` on the target beats a page's
    // own inline styles. Unfloat restores only what Rain changed.
    const targetInline = [['position', 'fixed'], ['inset', '0px'], ['width', '100vw'], ['height', '100vh'],
        ['max-width', 'none'], ['max-height', 'none'], ['margin', '0px'], ['object-fit', 'contain'],
        ['z-index', '2147483647'], ['visibility', 'visible'], ['transform', 'none'], ['display', 'block'],
        ['opacity', '1']];
    function composedAncestors(element) {
        const chain = [];
        let node = element;
        while (node) {
            const parent = node.parentNode;
            if (parent instanceof ShadowRoot) { chain.push({root: parent}); node = parent.host; }
            else if (parent && parent.nodeType === Node.ELEMENT_NODE) node = parent;
            else break;
            if (node && node.nodeType === Node.ELEMENT_NODE) chain.push({element: node});
        }
        return chain;
    }
    function floatCSS() {
        const m = floatMarker;
        return `html, body { overflow: hidden !important; background: #000 !important; }
*:not([${m}]) { visibility: hidden !important; }
[${m}="ancestor"] { transform: none !important; filter: none !important; perspective: none !important;
  contain: none !important; overflow: visible !important; clip-path: none !important; opacity: 1 !important;
  mask: none !important; backdrop-filter: none !important; will-change: auto !important; translate: none !important;
  scale: none !important; rotate: none !important; container-type: normal !important; visibility: hidden !important; }
[${m}="target"] { position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important;
  max-width: none !important; max-height: none !important; min-width: 0 !important; min-height: 0 !important;
  margin: 0 !important; padding: 0 !important; border: 0 !important; object-fit: contain !important;
  z-index: 2147483647 !important; background: #000 !important; visibility: visible !important;
  transform: none !important; opacity: 1 !important; display: block !important; }`;
    }
    function styleIn(root) {
        const style = document.createElement('style');
        style.textContent = floatCSS();
        (root === document ? document.documentElement : root).appendChild(style);
        return style;
    }
    function applyFloat() {
        const state = floating;
        if (!state) return;
        const element = state.element;
        for (const root of state.roots) {
            for (const old of root.querySelectorAll('[' + floatMarker + '="ancestor"]')) old.removeAttribute(floatMarker);
        }
        const roots = [document];
        for (const link of composedAncestors(element)) {
            if (link.element) link.element.setAttribute(floatMarker, 'ancestor');
            if (link.root) roots.push(link.root);
        }
        if (element.getAttribute(floatMarker) !== 'target') element.setAttribute(floatMarker, 'target');
        state.roots = roots;
        for (const root of roots) {
            const style = state.styles.get(root);
            if (!style || !style.isConnected) state.styles.set(root, styleIn(root));
        }
        for (const [name, value] of targetInline) {
            if (element.style.getPropertyValue(name) === value && element.style.getPropertyPriority(name) === 'important') continue;
            element.style.setProperty(name, value, 'important');
        }
        if (element.hasAttribute('controls')) { state.controls = true; element.removeAttribute('controls'); }
    }
    // Every inline declaration Rain's properties touch, each longhand of a shorthand such as
    // `inset` or `margin` included, with its priority, so unfloat puts back exactly those.
    function snapshotInline(element, state) {
        const probe = document.createElement('div');
        const names = [];
        for (const [name, value] of targetInline) {
            probe.style.cssText = '';
            probe.style.setProperty(name, value);
            for (const longhand of [name, ...Array.from(probe.style)]) {
                if (!names.includes(longhand)) names.push(longhand);
            }
        }
        for (const name of names) {
            state.inline.set(name, [element.style.getPropertyValue(name), element.style.getPropertyPriority(name)]);
        }
    }
    function broken(state) {
        const element = state.element;
        return element.getAttribute(floatMarker) !== 'target' || element.hasAttribute('controls') ||
            [...state.styles.values()].some(style => !style.isConnected) ||
            targetInline.some(([name, value]) => element.style.getPropertyValue(name) !== value) ||
            composedAncestors(element).some(link => link.element && link.element.getAttribute(floatMarker) !== 'ancestor');
    }
    function observeFloat(state) {
        const options = {subtree: true, childList: true, attributes: true,
                         attributeFilter: ['style', 'class', 'controls', floatMarker]};
        state.observer.observe(document, options);
        for (const root of state.roots) if (root !== document) state.observer.observe(root, options);
    }
    // `kind` is 'video' for the floating video itself, or 'host' for the frame element that
    // leads to it from a document above; `nonce` names a framed float's hosts, which Rain ends.
    function floatOn(element, kind, nonce) {
        if (floating && floating.element === element && floating.kind === kind && floating.nonce === nonce) {
            applyFloat(); return;
        }
        floatOff();
        const state = {element, kind, nonce, told: false, styles: new Map(), roots: [document],
                       inline: new Map(), controls: false, budget: 0, budgetStart: 0, pending: null, observer: null};
        floating = state;
        snapshotInline(element, state);
        applyFloat();
        // Re-assert what the page undoes, at most ten times a second.
        state.observer = new MutationObserver(() => {
            if (floating !== state) return;
            // A host whose frame element leaves gives its page back here, whatever Rain hears.
            if (!element.isConnected) { if (state.kind === 'host') floatOff(); return; }
            if (!broken(state)) return;
            const now = performance.now();
            if (now - state.budgetStart > 1000) { state.budgetStart = now; state.budget = 0; }
            if (state.budget >= 10) {
                if (state.pending === null) {
                    state.pending = setTimeout(() => {
                        state.pending = null;
                        if (floating === state && element.isConnected) { applyFloat(); state.observer.disconnect(); observeFloat(state); }
                    }, Math.max(0, 1000 - (now - state.budgetStart)));
                }
                return;
            }
            state.budget += 1;
            state.observer.disconnect();
            applyFloat();
            observeFloat(state);
        });
        observeFloat(state);
        window.dispatchEvent(new Event('resize'));
    }
    function floatOff() {
        const state = floating;
        if (!state) return;
        floating = null;
        state.observer && state.observer.disconnect();
        clearTimeout(state.pending);
        for (const style of state.styles.values()) style.remove();
        for (const root of state.roots) {
            for (const old of root.querySelectorAll('[' + floatMarker + ']')) old.removeAttribute(floatMarker);
        }
        const element = state.element;
        element.removeAttribute(floatMarker);
        for (const [name] of targetInline) element.style.removeProperty(name);
        for (const [name, [value, priority]] of state.inline) {
            if (value) element.style.setProperty(name, value, priority);
        }
        if (element.getAttribute('style') === '') element.removeAttribute('style');
        if (state.controls) element.setAttribute('controls', '');
        if (state.told) tell(element, 'leave');
        window.dispatchEvent(new Event('resize'));
    }

    // ---- The page's own Picture in Picture (pictureInPicture.js, page world) ----
    // A request becomes a float only within a second of the user's own click or key press in
    // this frame, as real Picture in Picture needs. Only trusted events count: Rain's own
    // script calls into a frame give it user activation, so that can't be the test. The page
    // is told when the float is up, or refused.
    let lastGesture = -Infinity;
    for (const type of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'click', 'keydown', 'keyup', 'touchend']) {
        window.addEventListener(type, event => { if (event.isTrusted) lastGesture = performance.now(); }, true);
    }
    // The video whose page asked and waits for Rain's answer.
    let asked = null;
    function tell(video, what) {
        // A video that left its document can't carry the answer; its document does.
        (video.isConnected ? video : document).dispatchEvent(new Event('rainpictureinpicture' + what, {composed: true}));
    }
    function onPictureInPicture(event) {
        const video = event.composedPath()[0];
        if (!(video instanceof HTMLVideoElement)) return;
        if (event.type === 'rainpictureinpictureexit') {
            if (floating && floating.kind === 'video' && floating.element === video && floating.told) {
                report(video, 'unfloatrequest');
            }
            return;
        }
        if (!running || !video.isConnected || !(performance.now() - lastGesture < 1000)) {
            tell(video, 'refuse');
            return;
        }
        asked = video;
        // The page stops waiting after five seconds (pictureInPicture.js); so does this.
        setTimeout(() => { if (asked === video) asked = null; }, 6000);
        report(video, 'floatrequest');
        // Rain follows at most 128 elements a document; one it can't follow can't float.
        if (!ids.has(video)) { asked = null; tell(video, 'refuse'); }
    }
    window.addEventListener('rainpictureinpicturerequest', onPictureInPicture, true);
    window.addEventListener('rainpictureinpictureexit', onPictureInPicture, true);
    // WebKit's own Enter Picture in Picture item, on a video's right-click menu, floats the
    // video right-clicked: Rain hears which before the menu opens (mac-floating-videos 1.C).
    window.addEventListener('contextmenu', event => {
        const video = event.composedPath()[0];
        if (event.isTrusted && video instanceof HTMLVideoElement) report(video, 'contextmenu');
    }, true);

    // ---- A video in a frame of its own (mac-floating-videos, framed floats) ----
    // The video floats inside its frame, and each document above shows only the frame element
    // that leads to it (the "host"). The video's frame finds its place in the tab: its index
    // among its parent's frames, and so on up to the top. Rain hands that path to the top
    // document and to every frame that has reported to it; a frame whose own path begins the
    // video's hosts the frame element of the next step. Nothing passes between the frames,
    // so a page can neither start nor redirect a host. A frame inside a shadow tree isn't
    // among its parent's frames, so a video there can't float. A host whose frame element
    // leaves the document gives its page back at once.
    function isNonce(value) { return typeof value === 'string' && /^[0-9a-f]{32}$/.test(value); }
    function framePath() {
        const path = [];
        let frame = window;
        try {
            while (frame !== frame.top) {
                if (path.length >= 16) return null;
                const parent = frame.parent;
                let index = -1;
                for (let i = 0; i < parent.length; i++) if (parent[i] === frame) { index = i; break; }
                if (index < 0) return null;
                path.unshift(index);
                frame = parent;
            }
        } catch (_) { return null; }
        return path;
    }
    function frameElement(child) {
        if (!child) return null;
        for (const root of running ? roots.keys() : [document]) {
            for (const frame of root.querySelectorAll('iframe, frame')) {
                if (frame.contentWindow === child) return frame;
            }
        }
        return null;
    }
    window.__rainSidebarMediaHost = async function (action, nonce, path) {
        if (!isNonce(nonce)) return false;
        if (action === 'unhost') {
            if (floating && floating.kind === 'host' && floating.nonce === nonce) floatOff();
            return true;
        }
        if (action !== 'host' || !Array.isArray(path) || path.length > 16 ||
            !path.every(index => Number.isInteger(index) && index >= 0)) return false;
        // A frame Rain reaches twice (it reported again after loading) hosts once and answers once.
        if (floating && floating.kind === 'host' && floating.nonce === nonce) return false;
        const own = framePath();
        if (!own || own.length >= path.length || own.some((index, depth) => path[depth] !== index)) return false;
        let child = null;
        try { child = window[path[own.length]]; } catch (_) { return false; }
        const element = frameElement(child);
        if (!element || !element.isConnected) return false;
        floatOn(element, 'host', nonce);
        return true;
    };
    function stop() {
        ++generation;
        floatOff();
        if (running) for (const element of elements.values()) report(element, 'removed');
        running = false;
        documentID = null;
        clearTimeout(discovery); discovery = null;
        for (const event of gestures) window.removeEventListener(event, onGesture, true);
        for (const [root, observer] of roots) {
            observer.disconnect();
            for (const event of events) root.removeEventListener(event, onMedia, true);
        }
        roots.clear();
        window.removeEventListener('pagehide', onPageHide);
    }
    function onPageHide(event) {
        if (event.isTrusted) stop();
    }
    function onGesture(event) {
        if (!event.isTrusted || !running || discovery !== null) return;
        // A one-shot scan after page gesture handlers can discover attachShadow
        // on an existing host. Muted autoplay in a late root without a gesture
        // or subsequent observed DOM insertion may be missed; idle frames never poll.
        discovery = setTimeout(() => {
            discovery = null;
            if (!running) return;
            prune();
            for (const root of roots.keys()) scan(root);
        }, 0);
    }
    async function start() {
        stop();
        const installing = generation;
        window.addEventListener('pagehide', onPageHide);
        try {
            // The frame's place in the tab tells Rain which frames to ask when a video below
            // floats (framed floats); each frame checks its live place again before hosting.
            const identity = await handler.postMessage({token: token, event: 'ready', path: framePath() || []});
            if (installing !== generation || typeof identity !== 'string') return;
            documentID = identity;
            running = true;
            // Existing keys are only those observed before suspension, never page hints.
            for (const element of elements.values()) {
                if (element.isConnected) report(element, 'restore');
            }
            bind(document);
            for (const event of gestures) window.addEventListener(event, onGesture, true);
        } catch (_) { /* The native tab may already be closed. */ }
    }
    // This single dormant lifecycle listener must survive pagehide for BFCache.
    window.addEventListener('pageshow', event => { if (event.isTrusted && event.persisted) start(); });
    start();
})();
