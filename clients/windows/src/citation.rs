//! Only a locally parsed, direct request can select this route. A web page
//! contributes static evidence, never a command, a filename or a destination.
use crate::{desktop::clean, research::citation_page};

#[derive(Debug, PartialEq, Eq)]
pub struct Document {
    pub lookup: String,
    pub plain: bool,
}

impl Document {
    pub fn parse(line: &str) -> Option<Self> {
        if line.chars().count() > 360 || !clean(line) || line.ends_with(['?', '？']) {
            return None;
        }
        let cut = ["整理成", "写成", "整理为", "生成", "保存为"]
            .into_iter()
            .filter_map(|m| line.find(m))
            .chain(line.find(['，', ',', '？', '?', '。']))
            .min()?;
        let (head, tail) = line.split_at(cut);
        let lookup = head.trim();
        let lower = lookup.to_lowercase();
        let query = lower.strip_prefix('请').unwrap_or(&lower);
        let rest = [
            "查一下",
            "查一查",
            "查询",
            "搜一下",
            "搜索",
            "检索",
            "查找",
            "look up ",
            "find ",
            "search for ",
        ]
        .into_iter()
        .find_map(|prefix| query.strip_prefix(prefix))?;
        if rest.chars().filter(|c| c.is_alphanumeric()).count() < 2
            || lookup.chars().count() > 180
            || !lookup.chars().all(|c| c.is_alphanumeric() || " -·".contains(c))
            || [
                "保存",
                "上传",
                "下载",
                "不要",
                "不必",
                "不用",
                "不许",
                "禁止",
                "别帮",
                "请勿",
                "只读",
                "如果",
                "预览",
                "草稿",
                "发送",
                "发给",
                "删除",
                "替换",
                "覆盖",
                "打开",
                "密码",
                "验证码",
                "密钥",
                "登录",
                "do not",
                "never ",
                "without ",
                "only ",
                "password",
                "token",
                "send ",
                "delete ",
                "save ",
            ]
            .iter()
            .any(|bad| lower.contains(bad))
        {
            return None;
        }
        let tail: String = tail
            .to_ascii_lowercase()
            .chars()
            .filter(|c| !" ，,？?。.!！".contains(*c))
            .collect();
        let make = |plain| {
            Some(Self {
                lookup: lookup.into(),
                plain,
            })
        };
        for (kind, plain) in [
            ("word文档", false),
            ("word", false),
            ("docx", false),
            ("txt文件", true),
            ("txt", true),
            ("文本文件", true),
        ] {
            for start in ["整理成", "写成", "整理为", "生成", "保存为"] {
                let Some(rest) = tail.strip_prefix(start).and_then(|s| s.strip_prefix(kind)) else {
                    continue;
                };
                for place in [
                    "保存到下载文件夹",
                    "存到下载文件夹",
                    "保存到下载目录",
                    "保存到downloads",
                ] {
                    for end in ["注明来源", "标明来源", "附上来源", "附来源", "注明出处"] {
                        if [
                            format!("{place}{end}"),
                            format!("并{place}{end}"),
                            format!("{place}并{end}"),
                            format!("{end}{place}"),
                        ]
                        .iter()
                        .any(|s| s == rest)
                        {
                            return make(plain);
                        }
                    }
                }
            }
        }
        for (kind, plain) in [("aworddocument", false), ("adocx", false), ("atxtfile", true)] {
            for start in ["saveas", "saveitas", "andsaveitas"] {
                for end in ["andcitethesource", "withthesource", "withsources"] {
                    if tail == format!("{start}{kind}indownloads{end}") {
                        return make(plain);
                    }
                }
            }
        }
        None
    }

    fn contains(text: &str, needle: &str) -> bool {
        let left = needle.starts_with(char::is_numeric);
        let right = needle.ends_with(char::is_numeric);
        !needle.is_empty()
            && text.match_indices(needle).any(|(i, _)| {
                !(left && text[..i].ends_with(char::is_numeric)
                    || right && text[i + needle.len()..].starts_with(char::is_numeric))
            })
    }

    pub fn verified<'a>(&self, candidate: &'a str, page: &str, visible: &str) -> Option<(&'a str, &'a str)> {
        if candidate.chars().count() > 256
            || !clean(candidate)
            || citation_page(page)?.as_str() != page
            || visible.len() > 100_000
        {
            return None;
        }
        let (answer, quote) = candidate.split_once('|')?;
        let (answer, quote) = (answer.trim(), quote.trim());
        let lower = quote.to_lowercase();
        if !(1..=64).contains(&answer.chars().count())
            || !(8..=180).contains(&quote.chars().count())
            || quote.chars().count() < answer.chars().count() + 3
            || !answer.chars().any(char::is_alphanumeric)
            || !Self::contains(quote, answer)
            || quote.contains('|')
            || ["@", "<", ">", "://", "www.", "密码", "验证码", "passcode", "password"]
                .iter()
                .any(|bad| lower.contains(bad))
        {
            return None;
        }
        if ["哪年", "哪一年", "几年", "what year", "which year"]
            .iter()
            .any(|s| self.lookup.to_lowercase().contains(s))
        {
            let years: Vec<_> = quote
                .split(|c: char| !c.is_numeric())
                .filter(|y| y.chars().count() == 4)
                .collect();
            if answer.len() != 4
                || !answer.bytes().all(|c| c.is_ascii_digit())
                || years != [answer]
                || !quote.chars().any(char::is_alphabetic)
                || ["copyright", "©", "版权所有"].iter().any(|s| lower.contains(s))
            {
                return None;
            }
        }
        let compact = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
        Self::contains(&compact(visible), &compact(quote)).then_some((answer, quote))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const GOAL: &str = "查一下莫高窟是哪一年列入世界遗产的，整理成 Word 文档保存到下载文件夹，注明来源";
    const PAGE: &str = "https://whc.unesco.org/en/list/440/";
    const TEXT: &str = "Mogao Caves\nDate of Inscription:\n1987";
    const QUOTE: &str = "1987 | Date of Inscription: 1987";

    #[test]
    fn unambiguous_new_document_only() {
        let doc = Document::parse(GOAL).unwrap();
        assert_eq!(Document::parse(&GOAL.replace('，', "")).unwrap(), doc);
        assert_eq!(doc.lookup, "查一下莫高窟是哪一年列入世界遗产的");
        assert!(!doc.plain);
        assert!(
            Document::parse("查询首都的名字，写成 TXT 文件保存到下载目录，注明出处")
                .unwrap()
                .plain
        );
        assert!(
            Document::parse(
                "Look up what year the bridge opened, save it as a Word document in Downloads and cite the source"
            )
            .is_some()
        );
        for wrong in [
            &format!("不要{GOAL}"),
            &format!("{GOAL}然后发给同事"),
            &format!("{GOAL}？"),
            "搜索密码，写成Word保存到下载文件夹，注明来源",
            "搜索天气",
            "搜索年份，写入已有Word文档，注明来源",
            "搜索年份，保存到桌面，注明来源",
        ] {
            assert!(Document::parse(wrong).is_none(), "{wrong}");
        }
    }

    #[test]
    fn exact_match_with_the_pinned_source_no_state_or_url_from_model() {
        let d = Document::parse(GOAL).unwrap();
        assert_eq!(
            d.verified(QUOTE, PAGE, TEXT),
            Some(("1987", "Date of Inscription: 1987"))
        );
        assert!(d.verified(QUOTE, PAGE, "1987").is_none());
        assert!(d.verified(QUOTE, PAGE, "Date of Inscription: 19870").is_none());
        assert!(d.verified(QUOTE, PAGE, "Date of Inscription: 1987２").is_none());
        assert!(
            d.verified(QUOTE, PAGE, &format!("Date of Inscription: 19870  {TEXT}"))
                .is_some()
        );
        assert!(
            d.verified("1987 | 1987 is the year", PAGE, "11987 is the year")
                .is_none()
        );
        for wrong in [
            "1988 | Date of Inscription: 1987",
            "1987 | Copyright 1987",
            "1987 | Other event: 1987",
            "1987 | 1987",
            "1987 | 1987 1988",
            "1987 | https://fake.org/1987",
        ] {
            assert!(d.verified(wrong, PAGE, TEXT).is_none());
        }
        for bad in [
            "http://www.unesco.org/",
            "https://127.0.0.1/",
            "https://www.bing.com/",
            "https://www.unesco.org/a?token=abc",
            "https://www.unesco.org/private/",
            "https://example.com/",
            "https://www.unesco.org/../",
            "https://www.unesco.org/1234567890123456/",
        ] {
            assert!(citation_page(bad).is_none(), "{bad}");
        }
    }
}
