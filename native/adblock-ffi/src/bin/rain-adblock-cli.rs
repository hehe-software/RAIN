use adblock::lists::{FilterSet, ParseOptions};
use rain_adblock_ffi::validated_resources_json;
use adblock::Engine;
use std::env;
use std::fs;
use std::io::{BufRead, Write};
use std::process;

// Must match AdblockEngine.cacheVersion. Unversioned engines are never loaded.
const ENGINE_CACHE_HEADER: &[u8] = b"rain-scriptlet-permissions-v1\n";

fn main() {
    let mut args = env::args().skip(1);
    let cmd = args.next().unwrap_or_default();
    match cmd.as_str() {
        "convert" => {
            let input = next_arg(&mut args);
            let output = next_arg(&mut args);
            convert(&input, &output);
        }
        "engine" => {
            let resources = next_arg(&mut args);
            let output = next_arg(&mut args);
            let lists: Vec<String> = args.collect();
            if lists.is_empty() {
                usage();
            }
            engine(&resources, &output, &lists);
        }
        "check" => {
            let list = next_arg(&mut args);
            let url = next_arg(&mut args);
            let source_url = next_arg(&mut args);
            let request_type = next_arg(&mut args);
            check(&list, &url, &source_url, &request_type);
        }
        "cosmetic" => {
            let resources = next_arg(&mut args);
            let url = next_arg(&mut args);
            let lists: Vec<String> = args.collect();
            if lists.is_empty() {
                usage();
            }
            cosmetic(&resources, &url, &lists);
        }
        "serve" => {
            let resources = next_arg(&mut args);
            let engine_dat = next_arg(&mut args);
            serve(&resources, &engine_dat);
        }
        _ => usage(),
    }
}

fn next_arg(args: &mut impl Iterator<Item = String>) -> String {
    args.next().unwrap_or_else(|| usage())
}

fn usage() -> ! {
    eprintln!("usage: rain-adblock-cli convert <in.txt> <out.json>");
    eprintln!("       rain-adblock-cli engine <resources.json> <out.dat> <in.txt>...");
    eprintln!("       rain-adblock-cli check <list.txt> <url> <source_url> <type>");
    eprintln!("       rain-adblock-cli cosmetic <resources.json> <url> <in.txt>...");
    eprintln!("       rain-adblock-cli serve <resources.json> <engine.dat>");
    process::exit(2);
}

fn load_engine(resources_path: &str, lists: &[String]) -> Engine {
    let mut set = FilterSet::new(false);
    for path in lists {
        let text = fs::read_to_string(path).unwrap_or_else(|e| {
            eprintln!("read {path}: {e}");
            process::exit(1);
        });
        set.add_filter_list(text, ParseOptions::default());
    }
    let mut engine = Engine::new_with_filter_set(set);
    match fs::read_to_string(resources_path) {
        Ok(text) => match validated_resources_json(&text) {
            Some(resources) => engine.use_resources(resources),
            None => { eprintln!("invalid Mac v2 resources"); process::exit(1); },
        },
        Err(e) => eprintln!("resources {resources_path}: {e}"),
    }
    engine
}

fn check(list_path: &str, url: &str, source_url: &str, request_type: &str) {
    let text = fs::read_to_string(list_path).unwrap_or_else(|e| {
        eprintln!("read {list_path}: {e}");
        process::exit(1);
    });
    let mut set = FilterSet::new(false);
    set.add_filter_list(text, ParseOptions::default());
    let engine = Engine::new_with_filter_set(set);
    let request = match rain_adblock_ffi::make_network_request(url, source_url, request_type) {
        Ok(request) => request,
        Err(e) => {
            eprintln!("request: {e}");
            println!("allow");
            return;
        }
    };
    if engine.check_network_request(&request).should_block() {
        println!("block");
    } else {
        println!("allow");
    }
}

fn convert(input: &str, output: &str) {
    let text = fs::read_to_string(input).unwrap_or_else(|e| {
        eprintln!("read {input}: {e}");
        process::exit(1);
    });
    let text = rain_adblock_ffi::content_blocking_source(&text);
    let mut set = FilterSet::new(true);
    set.add_filter_list(text, ParseOptions::default());
    let json = match set.into_content_blocking() {
        Ok((rules, _)) => serde_json::to_string(&rules).unwrap_or_else(|e| {
            eprintln!("json: {e}");
            process::exit(1);
        }),
        Err(()) => "[]".to_string(),
    };
    if let Some(parent) = std::path::Path::new(output).parent() {
        let _ = fs::create_dir_all(parent);
    }
    fs::write(output, json).unwrap_or_else(|e| {
        eprintln!("write {output}: {e}");
        process::exit(1);
    });
}

fn engine(resources_path: &str, output: &str, lists: &[String]) {
    let engine = load_engine(resources_path, lists);
    let mut bytes = ENGINE_CACHE_HEADER.to_vec();
    bytes.extend(engine.serialize());
    if let Some(parent) = std::path::Path::new(output).parent() {
        let _ = fs::create_dir_all(parent);
    }
    fs::write(output, bytes).unwrap_or_else(|e| {
        eprintln!("write {output}: {e}");
        process::exit(1);
    });
}

fn cosmetic(resources_path: &str, url: &str, lists: &[String]) {
    let engine = load_engine(resources_path, lists);
    let resources = engine.url_cosmetic_resources(url);
    println!(
        "hide={} procedural={} exceptions={} generichide={} injected_bytes={}",
        resources.hide_selectors.len(),
        resources.procedural_actions.len(),
        resources.exceptions.len(),
        resources.generichide,
        resources.injected_script.len()
    );
    for line in resources.injected_script.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("// name:") {
            println!("{}", rest.trim());
        }
    }
}

fn serve(resources_path: &str, engine_path: &str) {
    let bytes = fs::read(engine_path).unwrap_or_else(|e| {
        eprintln!("read {engine_path}: {e}");
        process::exit(1);
    });
    let mut engine = Engine::new_with_list_text("");
    let Some(payload) = bytes.strip_prefix(ENGINE_CACHE_HEADER) else {
        eprintln!("obsolete engine cache; rebuild with the engine command");
        process::exit(1);
    };
    if let Err(e) = engine.deserialize(payload) {
        eprintln!("deserialize {engine_path}: {e}");
        process::exit(1);
    }
    let text = fs::read_to_string(resources_path).unwrap_or_else(|e| {
        eprintln!("resources {resources_path}: {e}");
        process::exit(1);
    });
    let resources = validated_resources_json(&text).unwrap_or_else(|| {
        eprintln!("invalid Mac v2 resources");
        process::exit(1);
    });
    engine.use_resources(resources);

    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(line) => line,
            Err(e) => {
                eprintln!("stdin: {e}");
                process::exit(1);
            }
        };
        if line.trim().is_empty() {
            continue;
        }
        let value = match reply(&engine, &line) {
            Ok(value) => value,
            Err(err) => serde_json::json!({"id": null, "error": err}),
        };
        if !write_stdout_line(&mut stdout, &value) {
            break;
        }
    }
}

fn reply(engine: &Engine, line: &str) -> Result<serde_json::Value, String> {
    let value: serde_json::Value =
        serde_json::from_str(line).map_err(|e| format!("invalid json: {e}"))?;
    let obj = value
        .as_object()
        .ok_or_else(|| "expected object".to_string())?;
    let id = obj.get("id").cloned().unwrap_or(serde_json::Value::Null);
    let op = obj
        .get("op")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing op".to_string())?;
    match op {
        "net" => {
            let url = field_str(obj, "url")?;
            let source = field_str(obj, "source")?;
            let request_type = field_str(obj, "type")?;
            let block = match rain_adblock_ffi::make_network_request(url, source, request_type) {
                Ok(request) => engine.check_network_request(&request).should_block(),
                Err(_) => false,
            };
            Ok(serde_json::json!({"id": id, "block": block}))
        }
        "cosmetic" => {
            let url = field_str(obj, "url")?;
            let resources = engine.url_cosmetic_resources(url);
            let mut hide: Vec<String> = resources.hide_selectors.into_iter().collect();
            hide.sort_unstable();
            Ok(serde_json::json!({
                "id": id,
                "hide": hide,
                "generichide": resources.generichide,
                "script": resources.injected_script,
            }))
        }
        _ => Err("unknown op".to_string()),
    }
}

fn field_str<'a>(
    obj: &'a serde_json::Map<String, serde_json::Value>,
    key: &str,
) -> Result<&'a str, String> {
    obj.get(key)
        .and_then(|v| v.as_str())
        .ok_or_else(|| format!("missing {key}"))
}

fn write_stdout_line(stdout: &mut std::io::Stdout, value: &serde_json::Value) -> bool {
    let line = serde_json::to_string(value)
        .unwrap_or_else(|_| "{\"id\":null,\"error\":\"encode\"}".to_string());
    writeln!(stdout, "{}", line).is_ok() && stdout.flush().is_ok()
}
