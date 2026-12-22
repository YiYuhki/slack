//! Outbound requests to addresses chosen by users: link previews and outgoing webhooks.
//! They must not become a way into the private network, so only public IPs are reachable.
use std::{
    cell::RefCell,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::{Arc, LazyLock},
    time::Duration,
};

use futures_util::StreamExt;
use html5ever::tokenizer::{
    states::RawKind, BufferQueue, TagKind, Token, TokenSink, TokenSinkResult, Tokenizer,
    TokenizerOpts,
};
use regex::Regex;
use reqwest::{
    dns::{Addrs, Name, Resolve, Resolving},
    redirect::Policy,
    Client,
};
use serde::Serialize;
use url::{Host, Url};

const MAX_PAGE: usize = 512 * 1024;

fn is_public(ip: IpAddr) -> bool {
    fn v4(ip: Ipv4Addr) -> bool {
        let [a, b, c, _] = ip.octets();
        !(ip.is_private()
            || ip.is_loopback()
            || ip.is_link_local()
            || ip.is_broadcast()
            || ip.is_documentation()
            || a == 0
            || a >= 224
            || (a == 100 && (64..128).contains(&b))
            || (a == 192 && b == 0 && c == 0)
            || (a == 198 && (b == 18 || b == 19)))
    }
    fn v6(ip: Ipv6Addr) -> bool {
        // Global unicast only, minus ranges that embed or tunnel an IPv4 address.
        let s = ip.segments();
        s[0] & 0xe000 == 0x2000
            && s[0] != 0x2002
            && !(s[0] == 0x2001 && (s[1] == 0 || s[1] == 0xdb8))
    }
    match ip {
        IpAddr::V4(ip) => v4(ip),
        IpAddr::V6(ip) => v6(ip),
    }
}

/// Filters at resolution time, so a name cannot pass a check and then resolve elsewhere.
struct PublicOnly;

impl Resolve for PublicOnly {
    fn resolve(&self, name: Name) -> Resolving {
        Box::pin(async move {
            let found: Vec<SocketAddr> = tokio::net::lookup_host((name.as_str(), 0))
                .await?
                .filter(|a| is_public(a.ip()))
                .collect();
            if found.is_empty() {
                return Err("no public address".into());
            }
            Ok(Box::new(found.into_iter()) as Addrs)
        })
    }
}

/// Literal IPs never reach the resolver and are checked here.
pub fn allowed(url: &Url, private_ok: bool) -> bool {
    let host_ok = match url.host() {
        Some(Host::Domain(_)) => true,
        Some(Host::Ipv4(ip)) => is_public(ip.into()),
        Some(Host::Ipv6(ip)) => is_public(ip.into()),
        None => false,
    };
    matches!(url.scheme(), "http" | "https") && (host_ok || private_ok)
}

pub fn client(private_ok: bool) -> reqwest::Result<Client> {
    let policy = Policy::custom(move |a| {
        if a.previous().len() > 3 || !allowed(a.url(), private_ok) {
            a.stop()
        } else {
            a.follow()
        }
    });
    let builder = Client::builder()
        .no_proxy()
        .redirect(policy)
        .timeout(Duration::from_secs(6))
        .user_agent("MaruBot/1.0 (link preview)");
    if private_ok {
        builder.build()
    } else {
        builder.dns_resolver(Arc::new(PublicOnly)).build()
    }
}

/// Reads at most `max` bytes, whatever the server claims or sends.
pub async fn read_limited(res: reqwest::Response, max: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let mut stream = res.bytes_stream();
    while let Some(chunk) = stream.next().await {
        out.extend_from_slice(&chunk.ok()?);
        if out.len() >= max {
            out.truncate(max);
            break;
        }
    }
    Some(out)
}

#[derive(Serialize, Debug, PartialEq)]
pub struct Preview {
    pub url: String,
    pub site: String,
    pub title: String,
    pub description: String,
}

pub fn links(body: &str) -> Vec<Url> {
    static LINK: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"https?://[^\s<>]+[^\s<>.,!?;:)\]}"'`]"#).unwrap());
    LINK.find_iter(body)
        .filter_map(|m| Url::parse(m.as_str()).ok())
        .take(3)
        .collect()
}

pub async fn preview(http: &Client, url: &Url, private_ok: bool) -> Option<Preview> {
    if !allowed(url, private_ok) {
        return None;
    }
    let res = http
        .get(url.clone())
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?;
    let kind = res.headers().get("content-type")?.to_str().ok()?.to_owned();
    if !kind.starts_with("text/html") {
        return None;
    }
    let page = read_limited(res, MAX_PAGE).await?;
    parse_preview(url, &decode(&kind, &page))
}

/// Many Korean sites still serve EUC-KR, named in the header or in a `<meta>` near the top.
fn decode(content_type: &str, page: &[u8]) -> String {
    static CHARSET: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)charset\s*=\s*["']?([\w-]+)"#).unwrap());
    let top = String::from_utf8_lossy(&page[..page.len().min(2048)]);
    let encoding = [content_type, &top]
        .iter()
        .find_map(|t| encoding_rs::Encoding::for_label(CHARSET.captures(t)?[1].as_bytes()))
        .unwrap_or(encoding_rs::UTF_8);
    encoding.decode(page).0.into_owned()
}

/// Picks out `<title>` and `<meta>`. Only tokenizes: building a tree from hostile markup
/// (say, 100,000 nested tags) takes quadratic time.
#[derive(Default)]
struct Head {
    in_title: RefCell<bool>,
    title: RefCell<Option<String>>,
    metas: RefCell<Vec<(String, String)>>,
}

impl TokenSink for Head {
    type Handle = ();

    fn process_token(&self, token: Token, _line: u64) -> TokenSinkResult<()> {
        match token {
            Token::CharacterTokens(text) if *self.in_title.borrow() => {
                let mut title = self.title.borrow_mut();
                title.get_or_insert_default().push_str(&text);
            }
            Token::TagToken(tag) => {
                let start = tag.kind == TagKind::StartTag;
                *self.in_title.borrow_mut() =
                    start && &*tag.name == "title" && self.title.borrow().is_none();
                match &*tag.name {
                    "title" if start => return TokenSinkResult::RawData(RawKind::Rcdata),
                    "script" | "style" if start => {
                        return TokenSinkResult::RawData(RawKind::Rawtext)
                    }
                    "meta" => {
                        let attr = |n: &str| {
                            let a = tag.attrs.iter().find(|a| &*a.name.local == n)?;
                            Some(a.value.to_string())
                        };
                        if let (Some(key), Some(value)) =
                            (attr("property").or_else(|| attr("name")), attr("content"))
                        {
                            if !value.trim().is_empty() {
                                self.metas.borrow_mut().push((key, value));
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
        TokenSinkResult::Continue
    }
}

fn parse_preview(url: &Url, page: &str) -> Option<Preview> {
    let input = BufferQueue::default();
    input.push_back(page.into());
    let tokenizer = Tokenizer::new(Head::default(), TokenizerOpts::default());
    // Pauses at </script>, which this sink does not care about.
    while !input.is_empty() {
        let _ = tokenizer.feed(&input);
    }
    tokenizer.end();
    let head = tokenizer.sink;
    let metas = head.metas.into_inner();
    let meta = |key: &str| metas.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
    let clip = |s: &str, n: usize| {
        let s = s.split_whitespace().collect::<Vec<_>>().join(" ");
        s.chars().take(n).collect::<String>()
    };
    let title = clip(&meta("og:title").or_else(|| head.title.into_inner())?, 200);
    if title.is_empty() {
        return None;
    }
    let about = meta("og:description").or_else(|| meta("description"));
    Some(Preview {
        url: url.to_string(),
        site: clip(
            &meta("og:site_name").unwrap_or_else(|| url.host_str().unwrap_or("").into()),
            80,
        ),
        title,
        description: clip(&about.unwrap_or_default(), 300),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_private_addresses() {
        for u in [
            "http://127.0.0.1/",
            "http://2130706433/",
            "http://10.1.2.3",
            "http://169.254.169.254/latest",
            "http://[::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[fd00::1]/",
            "http://100.64.0.1/",
            "file:///etc/passwd",
        ] {
            assert!(!allowed(&Url::parse(u).unwrap(), false), "{u}");
        }
        assert!(allowed(&Url::parse("https://8.8.8.8/").unwrap(), false));
    }

    #[test]
    fn reads_page_metadata() {
        let url = Url::parse("https://a.kr/x").unwrap();
        let p = parse_preview(
            &url,
            r#"<title>T</title><meta property="og:title" content=" 제목 "><meta name="description" content="d">"#,
        )
        .unwrap();
        assert_eq!(
            (p.title.as_str(), p.description.as_str(), p.site.as_str()),
            ("제목", "d", "a.kr")
        );
        assert!(parse_preview(&url, "<p>no title</p>").is_none());
        let p = parse_preview(
            &url,
            "<script>'<title>no</title>'</script><title>A &amp; B</title><svg><title>x</title>",
        );
        assert_eq!(p.unwrap().title, "A & B");
    }

    #[test]
    fn hostile_markup_is_cheap() {
        let url = Url::parse("https://a.kr/x").unwrap();
        let start = std::time::Instant::now();
        for tag in [
            "<div>",
            "<b>",
            "<a><div>",
            "<meta a=\"",
            "<title>",
            "<script>",
            "<!--",
        ] {
            parse_preview(&url, &tag.repeat(MAX_PAGE / tag.len()));
        }
        assert!(
            start.elapsed() < Duration::from_secs(5),
            "{:?}",
            start.elapsed()
        );
    }

    #[test]
    fn decodes_korean_charsets() {
        let (page, ..) = encoding_rs::EUC_KR.encode("<meta charset=euc-kr><title>한글</title>");
        assert!(decode("text/html", &page).contains("한글"));
        assert!(decode("text/html; charset=EUC-KR", &page).contains("한글"));
        assert!(decode("text/html", "한글".as_bytes()).contains("한글"));
    }

    #[test]
    fn finds_links() {
        let l = links("보기: https://a.kr/x. (http://b.kr/y)");
        assert_eq!(
            l.iter().map(Url::as_str).collect::<Vec<_>>(),
            ["https://a.kr/x", "http://b.kr/y"]
        );
    }
}
