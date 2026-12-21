//! Outbound requests to addresses chosen by users: link previews and outgoing webhooks.
//! They must not become a way into the private network, so only public IPs are reachable.
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::{Arc, LazyLock},
    time::Duration,
};

use futures_util::StreamExt;
use regex::Regex;
use reqwest::{
    dns::{Addrs, Name, Resolve, Resolving},
    redirect::Policy,
    Client,
};
use scraper::{Html, Selector};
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
    let html = res
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|t| t.starts_with("text/html"));
    if !html {
        return None;
    }
    let page = read_limited(res, MAX_PAGE).await?;
    parse_preview(url, &String::from_utf8_lossy(&page))
}

fn parse_preview(url: &Url, page: &str) -> Option<Preview> {
    let doc = Html::parse_document(page);
    let clip = |s: &str, n: usize| {
        let s = s.split_whitespace().collect::<Vec<_>>().join(" ");
        s.chars().take(n).collect::<String>()
    };
    let meta = |key: &str| {
        let q = format!(r#"meta[property="{key}"], meta[name="{key}"]"#);
        let sel = Selector::parse(&q).ok()?;
        let v = doc.select(&sel).next()?.value().attr("content")?;
        (!v.trim().is_empty()).then(|| v.to_owned())
    };
    let title = meta("og:title").or_else(|| {
        let sel = Selector::parse("title").ok()?;
        Some(doc.select(&sel).next()?.text().collect())
    })?;
    let title = clip(&title, 200);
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
