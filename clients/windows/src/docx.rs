//! Three fixed OPC parts in an uncompressed ZIP. No external relationships,
//! macros, embedded files, user-supplied XML, templates or Word installation.
const TYPES: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
</Types>"#;
const RELS: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>"#;

fn document(body: &str) -> String {
    let mut out = String::from(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>"#,
    );
    for paragraph in body.replace("\r\n", "\n").replace('\r', "\n").split('\n') {
        out.push_str("<w:p><w:r>");
        for (i, span) in paragraph.split('\t').enumerate() {
            if i > 0 {
                out.push_str("<w:tab/>");
            }
            out.push_str(r#"<w:t xml:space="preserve">"#);
            out.push_str(&span.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;"));
            out.push_str("</w:t>");
        }
        out.push_str("</w:r></w:p>");
    }
    out.push_str("<w:sectPr/></w:body></w:document>");
    out
}

fn crc(bytes: &[u8]) -> u32 {
    let mut value = !0u32;
    for &byte in bytes {
        value ^= u32::from(byte);
        for _ in 0..8 {
            value = (value >> 1) ^ if value & 1 != 0 { 0xedb88320 } else { 0 };
        }
    }
    !value
}
fn shorts(out: &mut Vec<u8>, v: &[u16]) {
    for n in v {
        out.extend(n.to_le_bytes());
    }
}
fn integer(out: &mut Vec<u8>, v: u32) {
    out.extend(v.to_le_bytes());
}

pub(super) fn package(body: &str) -> Vec<u8> {
    let xml = document(body);
    let mut file = Vec::new();
    let mut directory = Vec::new();
    for (path, data) in [
        ("[Content_Types].xml", TYPES),
        ("_rels/.rels", RELS),
        ("word/document.xml", &xml),
    ] {
        let offset = file.len() as u32;
        integer(&mut file, 0x04034b50);
        integer(&mut directory, 0x02014b50);
        shorts(&mut directory, &[20]);
        let check = crc(data.as_bytes());
        for record in [&mut file, &mut directory] {
            shorts(record, &[20, 0, 0, 0, 33]); // version, flags, store, 1980-01-01
            integer(record, check);
            integer(record, data.len() as u32);
            integer(record, data.len() as u32);
            shorts(record, &[path.len() as u16, 0]);
        }
        file.extend(path.as_bytes());
        file.extend(data.as_bytes());
        shorts(&mut directory, &[0, 0, 0]);
        integer(&mut directory, 0);
        integer(&mut directory, offset);
        directory.extend(path.as_bytes());
    }
    let start = file.len() as u32;
    file.extend(&directory);
    integer(&mut file, 0x06054b50);
    shorts(&mut file, &[0, 0, 3, 3]);
    integer(&mut file, directory.len() as u32);
    integer(&mut file, start);
    shorts(&mut file, &[0]);
    file
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn docx_keeps_user_markup_inert() {
        assert_eq!(crc(b"123456789"), 0xcbf43926);
        let s = document("🌱\r\n\t<test> & </w:t>");
        assert!(s.contains("🌱</w:t>"));
        assert!(s.contains("&lt;test&gt; &amp; &lt;/w:t&gt;"));
        assert_eq!(s.matches("<w:p>").count(), 2);
        assert_eq!(s.matches("<w:tab/>").count(), 1);
    }
}
