// Offline test driver only. The release ACP does not link this crate.
use aster_search::{engines::*, HtmlParser};
use std::io::{self, BufRead};

fn main() {
    for line in io::stdin().lock().lines() {
        let row: serde_json::Value = serde_json::from_str(&line.unwrap()).unwrap();
        let page = row["html"].as_str().unwrap();
        let result = match row["engine"].as_str().unwrap() {
            "ddg" => DuckDuckGoParser.validate(page),
            "brave" => BraveParser.validate(page),
            "brave_browser" => BraveBrowserParser.validate(page),
            "g" => GoogleParser.validate(page),
            "baidu" => BaiduParser.validate(page),
            "bing_browser" => BingBrowserParser.validate(page),
            "sogou" => SogouParser.validate(page),
            "so360" => So360Parser.validate(page),
            _ => unreachable!(),
        };
        println!("{}", result.is_err_and(|e| e.kind() == "challenge"));
    }
}
