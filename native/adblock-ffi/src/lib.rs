use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::{Request, RequestError};
use adblock::resources::{PermissionMask, Resource};
use adblock::Engine;
use base64::Engine as _;
use regex::Regex;
use std::sync::OnceLock;
use std::borrow::Cow;
use std::collections::HashSet;
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::slice;

unsafe extern "C" {
    fn malloc(size: usize) -> *mut u8;
    fn free(ptr: *mut u8);
}

const TRUSTED: u8 = 1 << 0;
// uBO's requiresTrust applies to every spelling of this resource.
const BASE_REQUIRES_TRUST: &[&str] = &["replace-node-text.js"];

pub struct RainEngine {
    inner: Engine,
}

fn utf8<'a>(ptr: *const c_char, len: usize) -> Option<&'a str> {
    if len == 0 {
        return Some("");
    }
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { slice::from_raw_parts(ptr as *const u8, len) };
    std::str::from_utf8(bytes).ok()
}

fn malloc_copy(bytes: &[u8], nul_terminate: bool) -> *mut u8 {
    let extra = usize::from(nul_terminate);
    let size = bytes.len().saturating_add(extra).max(1);
    let p = unsafe { malloc(size) };
    if p.is_null() {
        return ptr::null_mut();
    }
    unsafe {
        if !bytes.is_empty() {
            ptr::copy_nonoverlapping(bytes.as_ptr(), p, bytes.len());
        }
        if nul_terminate {
            *p.add(bytes.len()) = 0;
        } else if bytes.is_empty() {
            *p = 0;
        }
    }
    p
}

fn malloc_str(s: &str) -> *mut c_char {
    malloc_copy(s.as_bytes(), true) as *mut c_char
}

fn catch_ptr<T, F: FnOnce() -> *mut T>(f: F) -> *mut T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(ptr::null_mut())
}

fn catch_bool<F: FnOnce() -> bool>(f: F) -> bool {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(false)
}

fn catch_unit<F: FnOnce()>(f: F) {
    let _ = catch_unwind(AssertUnwindSafe(f));
}

fn engine<'a>(e: *const RainEngine) -> Option<&'a RainEngine> {
    if e.is_null() {
        None
    } else {
        Some(unsafe { &*e })
    }
}

fn engine_mut<'a>(e: *mut RainEngine) -> Option<&'a mut RainEngine> {
    if e.is_null() {
        None
    } else {
        Some(unsafe { &mut *e })
    }
}

/// Build a network [`Request`]. `source_url` must include a path (`/` is
/// appended when the origin has none). The authority port is stripped so
/// hostname-anchored filters like `||localhost/ads` match `localhost:8766`.
pub fn make_network_request(
    url: &str,
    source_url: &str,
    request_type: &str,
) -> Result<Request, RequestError> {
    let url = normalize_network_url(url);
    let source_url = normalize_network_url(source_url);
    Request::new(&url, &source_url, request_type, "get")
}

fn normalize_network_url(url: &str) -> Cow<'_, str> {
    let stripped = strip_authority_port(url);
    ensure_path(stripped)
}

fn ensure_path(url: Cow<'_, str>) -> Cow<'_, str> {
    let Some(scheme_end) = url.find("://") else {
        return url;
    };
    let rest = &url[scheme_end + 3..];
    if rest.find(['/', '?', '#']).is_none() {
        let mut owned = url.into_owned();
        owned.push('/');
        Cow::Owned(owned)
    } else {
        url
    }
}

fn strip_authority_port(url: &str) -> Cow<'_, str> {
    let Some(scheme_end) = url.find("://") else {
        return Cow::Borrowed(url);
    };
    let auth_start = scheme_end + 3;
    let rest = &url[auth_start..];
    let auth_rel_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..auth_rel_end];
    if authority.is_empty() {
        return Cow::Borrowed(url);
    }
    let hostport = match authority.rfind('@') {
        Some(i) => &authority[i + 1..],
        None => authority,
    };
    let port_colon = if hostport.starts_with('[') {
        hostport.find(']').and_then(|end| {
            let after = &hostport[end + 1..];
            if after.starts_with(':')
                && !after[1..].is_empty()
                && after[1..].bytes().all(|b| b.is_ascii_digit())
            {
                Some(authority.len() - after.len())
            } else {
                None
            }
        })
    } else {
        hostport.rfind(':').and_then(|i| {
            let port = &hostport[i + 1..];
            if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) {
                Some(authority.len() - hostport.len() + i)
            } else {
                None
            }
        })
    };
    let Some(port_colon) = port_colon else {
        return Cow::Borrowed(url);
    };
    let abs_colon = auth_start + port_colon;
    let abs_after_port = auth_start + auth_rel_end;
    let mut out = String::with_capacity(url.len());
    out.push_str(&url[..abs_colon]);
    out.push_str(&url[abs_after_port..]);
    Cow::Owned(out)
}

/// Filter-list text with every cosmetic exception line removed.
/// WKContentRuleList cannot express "un-hide", and adblock-rust turns
/// `host#@#sel` into a global hide with `unless-domain`, so these lines
/// must never reach `into_content_blocking`.
pub fn content_blocking_source(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut iter = text
        .split('\n')
        .filter(|line| !is_cosmetic_exception_line(line));
    if let Some(first) = iter.next() {
        out.push_str(first);
        for line in iter {
            out.push('\n');
            out.push_str(line);
        }
    }
    out
}

fn is_cosmetic_exception_line(line: &str) -> bool {
    let trimmed = line.trim();
    let Some(hash) = trimmed.find('#') else {
        return false;
    };
    let sep = &trimmed[hash..];
    sep.starts_with("#@#")
        || sep.starts_with("#@$#")
        || sep.starts_with("#@?#")
        || sep.starts_with("#@$?#")
}

#[no_mangle]
pub extern "C" fn rain_adblock_convert_to_content_blocking(
    list: *const c_char,
    len: usize,
    out_rule_count: *mut u32,
) -> *mut c_char {
    catch_ptr(|| {
        let text = match utf8(list, len) {
            Some(s) => content_blocking_source(s),
            None => return ptr::null_mut(),
        };
        let mut set = FilterSet::new(true);
        set.add_filter_list(text, ParseOptions::default());
        let (rules, _) = match set.into_content_blocking() {
            Ok(v) => v,
            Err(()) => return ptr::null_mut(),
        };
        if !out_rule_count.is_null() {
            unsafe {
                *out_rule_count = rules.len() as u32;
            }
        }
        match serde_json::to_string(&rules) {
            Ok(json) => malloc_str(&json),
            Err(_) => ptr::null_mut(),
        }
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_create(list: *const c_char, len: usize) -> *mut RainEngine {
    catch_ptr(|| {
        let text = match utf8(list, len) {
            Some(s) => s.to_owned(),
            None => return ptr::null_mut(),
        };
        let mut set = FilterSet::new(false);
        set.add_filter_list(text, ParseOptions::default());
        Box::into_raw(Box::new(RainEngine {
            inner: Engine::new_with_filter_set(set),
        }))
    })
}

/// All input arrays and list buffers are borrowed for this call only. A zero
/// count accepts null arrays. Invalid UTF-8 or unknown permission bits fail closed.
#[no_mangle]
pub extern "C" fn rain_engine_create_lists(
    texts: *const *const c_char,
    lens: *const usize,
    masks: *const u8,
    count: usize,
) -> *mut RainEngine {
    catch_ptr(|| {
        let mut set = FilterSet::new(false);
        if count != 0 {
            if texts.is_null()
                || lens.is_null()
                || masks.is_null()
                || count > isize::MAX as usize / std::mem::size_of::<*const c_char>()
            {
                return ptr::null_mut();
            }
            let texts = unsafe { slice::from_raw_parts(texts, count) };
            let lens = unsafe { slice::from_raw_parts(lens, count) };
            let masks = unsafe { slice::from_raw_parts(masks, count) };
            for ((&text, &len), &mask) in texts.iter().zip(lens).zip(masks) {
                if mask & !TRUSTED != 0 || len > isize::MAX as usize {
                    return ptr::null_mut();
                }
                let Some(text) = utf8(text, len) else {
                    return ptr::null_mut();
                };
                set.add_filter_list(
                    text.to_owned(),
                    ParseOptions {
                        permissions: PermissionMask::from_bits(mask),
                        ..ParseOptions::default()
                    },
                );
            }
        }
        Box::into_raw(Box::new(RainEngine {
            inner: Engine::new_with_filter_set(set),
        }))
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_deserialize(bytes: *const u8, len: usize) -> *mut RainEngine {
    catch_ptr(|| {
        if bytes.is_null() {
            return ptr::null_mut();
        }
        let data = unsafe { slice::from_raw_parts(bytes, len) };
        let mut inner = Engine::new_with_list_text("");
        if inner.deserialize(data).is_err() {
            return ptr::null_mut();
        }
        Box::into_raw(Box::new(RainEngine { inner }))
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_serialize(e: *const RainEngine, out_len: *mut usize) -> *mut u8 {
    catch_ptr(|| {
        if out_len.is_null() {
            return ptr::null_mut();
        }
        let Some(engine) = engine(e) else {
            return ptr::null_mut();
        };
        let bytes = engine.inner.serialize();
        unsafe {
            *out_len = bytes.len();
        }
        malloc_copy(&bytes, false)
    })
}

/// Mac v2 only. Validate the entire replacement before touching the live engine.
/// Keep the literal tokenizer and permission rules aligned with build_resources.py.
pub fn validated_resources_json(text: &str) -> Option<Vec<Resource>> {
    let payload: serde_json::Value = serde_json::from_str(text).ok()?;
    if payload.get("format")?.as_u64()? != 2 || !payload.is_object() {
        return None;
    }
    let resources: Vec<Resource> = serde_json::from_value(payload.get("resources")?.clone()).ok()?;
    if resources.is_empty() {
        return None;
    }
    static PLACEHOLDER: OnceLock<Option<Regex>> = OnceLock::new();
    static LITERAL: OnceLock<Option<Regex>> = OnceLock::new();
    // Cache compilation failure too: Release aborts on panic across this FFI path.
    let placeholder = PLACEHOLDER
        .get_or_init(|| Regex::new(r"\{\{[0-9]+\}\}").ok())
        .as_ref()?;
    let literal = LITERAL.get_or_init(|| Regex::new(
        r#"//[^\r\n\u{2028}\u{2029}]*|/\*[\s\S]*?\*/|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|`(?:\\[\s\S]|[^`\\])*`|/(?:\\[^\r\n]|\[(?:\\[^\r\n]|[^\]\\\r\n])*\]|[^/\\\[\r\n])+/[a-z]*|\{\{[0-9]+\}\}"#
    ).ok())
        .as_ref()?;
    for resource in &resources {
        let requires_trust = resource.name.starts_with("trusted-")
            || BASE_REQUIRES_TRUST.contains(&resource.name.as_str())
            || resource.aliases.iter().any(|alias| alias.starts_with("trusted-"));
        if resource.name.is_empty() || (requires_trust && resource.permission.to_bits() & TRUSTED == 0) {
            return None;
        }
        let bytes = base64::engine::general_purpose::STANDARD.decode(&resource.content).ok()?;
        // Binary redirect resources are allowed; the generator uses the same
        // replacement decoding when checking content for template placeholders.
        let source = String::from_utf8_lossy(&bytes);
        if placeholder.is_match(&source) {
            if source.contains('`') {
                return None;
            }
            for token in literal.find_iter(&source) {
                let token = token.as_str();
                if placeholder.is_match(token) {
                    let Some(inner) = token.strip_prefix('"').and_then(|s| s.strip_suffix('"')) else {
                        return None;
                    };
                    if !placeholder.find(inner).is_some_and(|m| m.start() == 0 && m.end() == inner.len()) {
                        return None;
                    }
                }
            }
        }
    }
    Some(resources)
}

#[no_mangle]
pub extern "C" fn rain_engine_use_resources_json(
    e: *mut RainEngine,
    json: *const c_char,
    len: usize,
) -> bool {
    catch_bool(|| {
        let Some(engine) = engine_mut(e) else {
            return false;
        };
        let Some(text) = utf8(json, len) else {
            return false;
        };
        let Some(resources) = validated_resources_json(text) else {
            return false;
        };
        engine.inner.use_resources(resources);
        true
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_url_cosmetic_resources(
    e: *const RainEngine,
    url: *const c_char,
    len: usize,
) -> *mut c_char {
    catch_ptr(|| {
        let Some(engine) = engine(e) else {
            return ptr::null_mut();
        };
        let Some(url) = utf8(url, len) else {
            return ptr::null_mut();
        };
        let resources = engine.inner.url_cosmetic_resources(url);
        match serde_json::to_string(&resources) {
            Ok(json) => malloc_str(&json),
            Err(_) => ptr::null_mut(),
        }
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_hidden_class_id_selectors(
    e: *const RainEngine,
    classes_json: *const c_char,
    classes_len: usize,
    ids_json: *const c_char,
    ids_len: usize,
    exceptions_json: *const c_char,
    exceptions_len: usize,
) -> *mut c_char {
    catch_ptr(|| {
        let Some(engine) = engine(e) else {
            return ptr::null_mut();
        };
        let Some(classes_text) = utf8(classes_json, classes_len) else {
            return ptr::null_mut();
        };
        let Some(ids_text) = utf8(ids_json, ids_len) else {
            return ptr::null_mut();
        };
        let Some(exceptions_text) = utf8(exceptions_json, exceptions_len) else {
            return ptr::null_mut();
        };
        let Ok(classes) = serde_json::from_str::<Vec<String>>(classes_text) else {
            return ptr::null_mut();
        };
        let Ok(ids) = serde_json::from_str::<Vec<String>>(ids_text) else {
            return ptr::null_mut();
        };
        let Ok(exceptions) = serde_json::from_str::<HashSet<String>>(exceptions_text) else {
            return ptr::null_mut();
        };
        let selectors = engine
            .inner
            .hidden_class_id_selectors(&classes, &ids, &exceptions);
        match serde_json::to_string(&selectors) {
            Ok(json) => malloc_str(&json),
            Err(_) => ptr::null_mut(),
        }
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_should_block(
    e: *const RainEngine,
    url: *const c_char,
    url_len: usize,
    source_url: *const c_char,
    source_len: usize,
    request_type: *const c_char,
    type_len: usize,
) -> bool {
    catch_bool(|| {
        let Some(engine) = engine(e) else {
            return false;
        };
        let Some(url) = utf8(url, url_len) else {
            return false;
        };
        let Some(source_url) = utf8(source_url, source_len) else {
            return false;
        };
        let Some(request_type) = utf8(request_type, type_len) else {
            return false;
        };
        let Ok(request) = make_network_request(url, source_url, request_type) else {
            return false;
        };
        engine.inner.check_network_request(&request).should_block()
    })
}

#[no_mangle]
pub extern "C" fn rain_engine_destroy(e: *mut RainEngine) {
    catch_unit(|| {
        if e.is_null() {
            return;
        }
        drop(unsafe { Box::from_raw(e) });
    });
}

#[no_mangle]
pub extern "C" fn rain_adblock_free_string(s: *mut c_char) {
    catch_unit(|| {
        if s.is_null() {
            return;
        }
        unsafe { free(s as *mut u8) };
    });
}

#[no_mangle]
pub extern "C" fn rain_adblock_free_bytes(b: *mut u8, _len: usize) {
    catch_unit(|| {
        if b.is_null() {
            return;
        }
        unsafe { free(b) };
    });
}

#[no_mangle]
pub extern "C" fn rain_adblock_version() -> *const c_char {
    catch_unwind(|| {
        static VERSION: &[u8] = b"adblock 0.13.3+rain.2\0";
        VERSION.as_ptr() as *const c_char
    })
    .unwrap_or(ptr::null())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CStr;

    fn ptr_len(s: &str) -> (*const c_char, usize) {
        (s.as_ptr() as *const c_char, s.len())
    }

    #[test]
    fn bundled_v2_resources_do_not_panic_at_launch() {
        let bundled = include_str!(
            "../../../RainMac/Browser/BundleLayout/Browser/Resources/resources.json"
        );
        assert!(validated_resources_json(bundled).is_some());
    }

    #[test]
    fn v2_resources_reject_legacy_and_unsafe_templates() {
        let bundled: serde_json::Value = serde_json::from_str(include_str!(
            "../../../RainMac/Browser/BundleLayout/Browser/Resources/resources.json"
        ))
        .unwrap();
        assert!(validated_resources_json(&bundled["resources"].to_string()).is_none());

        for (name, source) in [
            ("example.js", "const arg = '{{1}}';"),
            ("example.js", "const arg = `{{1}}`;"),
            ("example.js", "const arg = \"{{1}}\"; const adjacent = ``;"),
            ("trusted-example.js", "const arg = \"{{1}}\";"),
            ("example.js", "const arg = {{1}};"),
        ] {
            // Clone an actual resource so each rejection exercises validation,
            // rather than failing Resource deserialization on an invalid fixture.
            let mut resource = bundled["resources"][0].clone();
            resource["name"] = serde_json::json!(name);
            resource["aliases"] = serde_json::json!([]);
            resource["permission"] = serde_json::json!(0);
            resource["content"] = serde_json::json!(
                base64::engine::general_purpose::STANDARD.encode(source)
            );
            let payload = serde_json::json!({ "format": 2, "resources": [resource] });
            assert!(
                serde_json::from_value::<Vec<Resource>>(payload["resources"].clone()).is_ok()
            );
            assert!(
                validated_resources_json(&payload.to_string()).is_none(),
                "accepted {name}: {source}"
            );
        }
    }

    #[test]
    fn smoke_convert_engine_serialize() {
        let list = "||ads.example^\n##.banner";
        let (lp, ln) = ptr_len(list);

        let mut count = 0u32;
        let json_ptr = rain_adblock_convert_to_content_blocking(lp, ln, &mut count);
        assert!(!json_ptr.is_null(), "convert returned null");
        assert!(count >= 2, "rule count {count}");
        let json = unsafe { CStr::from_ptr(json_ptr) }.to_str().unwrap();
        assert!(json.starts_with('['), "{json}");
        rain_adblock_free_string(json_ptr);

        let eng = rain_engine_create(lp, ln);
        assert!(!eng.is_null());

        let url = "https://ads.example/x.js";
        let src = "https://site.example/";
        let typ = "script";
        assert!(rain_engine_should_block(
            eng,
            url.as_ptr() as _,
            url.len(),
            src.as_ptr() as _,
            src.len(),
            typ.as_ptr() as _,
            typ.len(),
        ));

        let page = "https://site.example/";
        let cos_ptr = rain_engine_url_cosmetic_resources(eng, page.as_ptr() as _, page.len());
        assert!(!cos_ptr.is_null());
        let cos = unsafe { CStr::from_ptr(cos_ptr) }.to_str().unwrap();
        let classes = r#"["banner"]"#;
        let empty = "[]";
        let sels_ptr = rain_engine_hidden_class_id_selectors(
            eng,
            classes.as_ptr() as _,
            classes.len(),
            empty.as_ptr() as _,
            empty.len(),
            empty.as_ptr() as _,
            empty.len(),
        );
        assert!(!sels_ptr.is_null());
        let sels = unsafe { CStr::from_ptr(sels_ptr) }.to_str().unwrap();
        assert!(
            cos.contains(".banner") || sels.contains(".banner"),
            "cosmetic={cos} selectors={sels}"
        );
        rain_adblock_free_string(cos_ptr);
        rain_adblock_free_string(sels_ptr);

        let mut slen = 0usize;
        let bytes = rain_engine_serialize(eng, &mut slen);
        assert!(!bytes.is_null());
        assert!(slen > 0);
        let eng2 = rain_engine_deserialize(bytes, slen);
        assert!(!eng2.is_null());
        assert!(rain_engine_should_block(
            eng2,
            url.as_ptr() as _,
            url.len(),
            src.as_ptr() as _,
            src.len(),
            typ.as_ptr() as _,
            typ.len(),
        ));
        rain_adblock_free_bytes(bytes, slen);
        rain_engine_destroy(eng);
        rain_engine_destroy(eng2);

        let ver = unsafe { CStr::from_ptr(rain_adblock_version()) }
            .to_str()
            .unwrap();
        assert_eq!(ver, "adblock 0.13.3+rain.2");
    }

    #[test]
    fn convert_drops_cosmetic_exceptions() {
        let list = concat!(
            "! comment\n",
            "example-a.test#@#svg\n",
            "example-b.test#@$#body { overflow: auto }\n",
            "##.ad\n",
            "~example-c.test##.b\n",
            "example-d.test##.c\n",
            "@@||example-e.test^$document\n",
            "||ads.example-f.test/*\n",
        );
        let (lp, ln) = ptr_len(list);
        let mut count = 0u32;
        let json_ptr = rain_adblock_convert_to_content_blocking(lp, ln, &mut count);
        assert!(!json_ptr.is_null(), "convert returned null");
        let json = unsafe { CStr::from_ptr(json_ptr) }.to_str().unwrap();
        let rules: serde_json::Value = serde_json::from_str(json).unwrap();
        rain_adblock_free_string(json_ptr);
        let rules = rules.as_array().expect("rule list");

        assert!(
            rules.iter().all(|r| r["action"]["selector"] != "svg"),
            "svg hide must not be emitted: {rules:?}"
        );

        let ad = rules
            .iter()
            .find(|r| r["action"]["selector"] == ".ad")
            .expect(".ad");
        assert!(ad["trigger"].get("if-domain").is_none(), "{ad}");
        assert!(ad["trigger"].get("unless-domain").is_none(), "{ad}");

        let b = rules
            .iter()
            .find(|r| r["action"]["selector"] == ".b")
            .expect(".b");
        let unless = b["trigger"]["unless-domain"]
            .as_array()
            .expect("unless-domain");
        assert!(
            unless.iter().any(|d| domain_matches(d, "example-c.test")),
            "{b}"
        );
        assert!(b["trigger"].get("if-domain").is_none(), "{b}");

        let c = rules
            .iter()
            .find(|r| r["action"]["selector"] == ".c")
            .expect(".c");
        let if_domain = c["trigger"]["if-domain"].as_array().expect("if-domain");
        assert!(
            if_domain
                .iter()
                .any(|d| domain_matches(d, "example-d.test")),
            "{c}"
        );

        assert!(
            rules.iter().any(|r| {
                r["action"]["type"] == "block" && url_filter_has(r, "ads.example-f.test")
            }),
            "network block missing: {rules:?}"
        );
        assert!(
            rules.iter().any(|r| {
                r["action"]["type"] == "ignore-previous-rules"
                    && url_filter_has(r, "example-e.test")
            }),
            "@@ exception missing: {rules:?}"
        );
    }

    fn domain_matches(d: &serde_json::Value, host: &str) -> bool {
        d.as_str()
            .is_some_and(|s| s == host || s.strip_prefix('*') == Some(host))
    }

    fn url_filter_has(r: &serde_json::Value, needle: &str) -> bool {
        r["trigger"]["url-filter"]
            .as_str()
            .is_some_and(|f| f.replace('\\', "").contains(needle))
    }

    #[test]
    fn content_blocking_source_byte_identical_without_exceptions() {
        let text = concat!(
            "! comment\n",
            "##.ad\n",
            "#$#body { overflow: auto }\n",
            "#?#div:has(.x)\n",
            "~example-c.test##.b\n",
            "example-d.test##.c\n",
            "@@||example-e.test^$document\n",
            "||ads.example-f.test/*\n",
        );
        assert_eq!(content_blocking_source(text), text);
        assert_eq!(content_blocking_source(""), "");
    }

    #[test]
    fn normalize_appends_slash_and_strips_port() {
        assert_eq!(
            normalize_network_url("http://127.0.0.1:8766"),
            "http://127.0.0.1/"
        );
        assert_eq!(
            normalize_network_url("http://localhost:8766/ads/slot.json"),
            "http://localhost/ads/slot.json"
        );
        assert_eq!(
            normalize_network_url("http://user:pass@127.0.0.1:8766/track/b"),
            "http://user:pass@127.0.0.1/track/b"
        );
        assert_eq!(
            normalize_network_url("http://[::1]:8766/ads/slot.json"),
            "http://[::1]/ads/slot.json"
        );
        assert_eq!(
            normalize_network_url("https://example.com/x"),
            "https://example.com/x"
        );
    }

    #[test]
    fn should_block_localhost_with_port() {
        let list = "||localhost/ads/slot.json\n||127.0.0.1/ads/slot.json\n||localhost/track/beacon\n||127.0.0.1/track/b\n";
        let (lp, ln) = ptr_len(list);
        let eng = rain_engine_create(lp, ln);
        assert!(!eng.is_null());

        let cases = [
            (
                "http://127.0.0.1:8766/ads/slot.json",
                "http://127.0.0.1:8766",
                "xmlhttprequest",
            ),
            (
                "http://localhost:8766/track/beacon?x",
                "http://localhost:8766/",
                "xmlhttprequest",
            ),
            (
                "http://127.0.0.1:8766/track/b",
                "http://127.0.0.1:8766",
                "xmlhttprequest",
            ),
        ];
        for (url, src, typ) in cases {
            assert!(
                rain_engine_should_block(
                    eng,
                    url.as_ptr() as _,
                    url.len(),
                    src.as_ptr() as _,
                    src.len(),
                    typ.as_ptr() as _,
                    typ.len(),
                ),
                "expected block url={url} src={src}"
            );
        }
        rain_engine_destroy(eng);
    }
}
