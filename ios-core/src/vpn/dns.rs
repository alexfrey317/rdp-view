use std::net::Ipv4Addr;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DnsReply {
    Found(Ipv4Addr),
    NxDomain,
    NoRecords,
}

pub fn candidate_names(
    host: &str,
    default_domain: Option<&str>,
    split_dns: &[String],
) -> Vec<String> {
    let clean = host.trim().trim_end_matches('.');
    if clean.is_empty() {
        return Vec::new();
    }
    let mut domains: Vec<&str> = Vec::new();
    for raw in default_domain
        .into_iter()
        .chain(split_dns.iter().map(String::as_str))
    {
        for part in raw.split(|c: char| c.is_ascii_whitespace() || c == ',') {
            let d = part.trim().trim_matches('.');
            if !d.is_empty() && !domains.iter().any(|x| x.eq_ignore_ascii_case(d)) {
                domains.push(d);
            }
        }
    }

    let mut out = Vec::new();
    let mut push_unique = |name: String| {
        if !out
            .iter()
            .any(|existing: &String| existing.eq_ignore_ascii_case(&name))
        {
            out.push(name);
        }
    };

    if clean.contains('.') {
        push_unique(clean.to_string());
        for d in domains {
            if !clean
                .to_ascii_lowercase()
                .ends_with(&format!(".{}", d.to_ascii_lowercase()))
            {
                push_unique(format!("{clean}.{d}"));
            }
        }
    } else {
        for d in domains {
            push_unique(format!("{clean}.{d}"));
        }
        push_unique(clean.to_string());
    }
    out
}

pub fn build_a_query(tx_id: u16, name: &str) -> Result<Vec<u8>, String> {
    let trimmed = name.trim().trim_end_matches('.');
    if trimmed.is_empty() || trimmed.len() > 253 {
        return Err(format!("invalid DNS hostname: {name}"));
    }
    let mut pkt = Vec::with_capacity(12 + trimmed.len() + 6);
    pkt.extend_from_slice(&tx_id.to_be_bytes());
    pkt.extend_from_slice(&0x0100u16.to_be_bytes()); // Standard query, RD=1
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT=1
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ANCOUNT=0
    pkt.extend_from_slice(&0u16.to_be_bytes()); // NSCOUNT=0
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ARCOUNT=0

    for label in trimmed.split('.') {
        if label.is_empty() || label.len() > 63 || !label.is_ascii() {
            return Err(format!("invalid DNS label in hostname: {name}"));
        }
        pkt.push(label.len() as u8);
        pkt.extend_from_slice(label.as_bytes());
    }
    pkt.push(0);
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QTYPE = A
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QCLASS = IN
    Ok(pkt)
}

pub fn parse_a_response(tx_id: u16, queried_name: &str, packet: &[u8]) -> Result<DnsReply, String> {
    if packet.len() < 12 {
        return Err("DNS response shorter than 12-byte header".to_string());
    }
    let resp_id = u16::from_be_bytes([packet[0], packet[1]]);
    if resp_id != tx_id {
        return Err("DNS transaction ID mismatch".to_string());
    }
    let flags = u16::from_be_bytes([packet[2], packet[3]]);
    if flags & 0x8000 == 0 {
        return Err("DNS packet is not a response".to_string());
    }
    if (flags & 0x0200) != 0 {
        return Err("DNS response truncated (TC=1)".to_string());
    }

    let qdcount = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    let ancount = u16::from_be_bytes([packet[6], packet[7]]) as usize;
    if qdcount == 0 {
        return Err("DNS response missing echoed question".to_string());
    }

    let expected_qname = queried_name.trim_end_matches('.');
    let mut matched_question = false;
    let mut pos = 12;
    for _ in 0..qdcount {
        let (qname, next) = decode_name(packet, pos)?;
        if next + 4 > packet.len() {
            return Err("truncated DNS question section".to_string());
        }
        let qtype = u16::from_be_bytes([packet[next], packet[next + 1]]);
        let qclass = u16::from_be_bytes([packet[next + 2], packet[next + 3]]);
        if qname.eq_ignore_ascii_case(expected_qname) && qtype == 1 && qclass == 1 {
            matched_question = true;
        }
        pos = next + 4;
    }
    if !matched_question {
        return Err("DNS response question does not match query".to_string());
    }

    let rcode = flags & 0x000f;
    if rcode == 3 {
        return Ok(DnsReply::NxDomain);
    }
    if rcode != 0 {
        return Err(format!("DNS server returned error rcode {rcode}"));
    }

    let mut a_records: Vec<(String, Ipv4Addr)> = Vec::new();
    let mut cnames: Vec<(String, String)> = Vec::new();

    for _ in 0..ancount {
        let (owner, next) = decode_name(packet, pos)?;
        if next + 10 > packet.len() {
            return Err("truncated DNS answer header".to_string());
        }
        let rtype = u16::from_be_bytes([packet[next], packet[next + 1]]);
        let rclass = u16::from_be_bytes([packet[next + 2], packet[next + 3]]);
        let rdlength = u16::from_be_bytes([packet[next + 8], packet[next + 9]]) as usize;
        let rdata_start = next + 10;
        let rdata_end = rdata_start + rdlength;
        if rdata_end > packet.len() {
            return Err("truncated DNS answer rdata".to_string());
        }

        if rclass == 1 {
            if rtype == 1 && rdlength == 4 {
                let ip = Ipv4Addr::new(
                    packet[rdata_start],
                    packet[rdata_start + 1],
                    packet[rdata_start + 2],
                    packet[rdata_start + 3],
                );
                a_records.push((owner, ip));
            } else if rtype == 5 {
                let (target, _) = decode_name(packet, rdata_start)?;
                cnames.push((owner, target));
            }
        }
        pos = rdata_end;
    }

    let mut target = queried_name
        .trim()
        .trim_end_matches('.')
        .to_ascii_lowercase();
    for _ in 0..8 {
        if let Some((_, ip)) = a_records.iter().find(|(owner, _)| owner == &target) {
            return Ok(DnsReply::Found(*ip));
        }
        if let Some((_, next_target)) = cnames.iter().find(|(owner, _)| owner == &target) {
            target = next_target.clone();
        } else {
            break;
        }
    }

    Ok(DnsReply::NoRecords)
}

fn decode_name(packet: &[u8], start: usize) -> Result<(String, usize), String> {
    let mut labels = Vec::new();
    let mut pos = start;
    let mut return_pos: Option<usize> = None;
    let mut jumps = 0usize;

    loop {
        if pos >= packet.len() {
            return Err("DNS name extends past packet end".to_string());
        }
        let len = packet[pos];
        if len == 0 {
            let next = return_pos.unwrap_or(pos + 1);
            return Ok((labels.join("."), next));
        }
        if len & 0xc0 == 0xc0 {
            if pos + 1 >= packet.len() {
                return Err("truncated DNS compression pointer".to_string());
            }
            jumps += 1;
            if jumps > 16 {
                return Err("DNS compression pointer loop".to_string());
            }
            if return_pos.is_none() {
                return_pos = Some(pos + 2);
            }
            let ptr = (((len & 0x3f) as usize) << 8) | (packet[pos + 1] as usize);
            if ptr >= packet.len() {
                return Err("DNS compression pointer out of bounds".to_string());
            }
            pos = ptr;
            continue;
        }
        if len & 0xc0 != 0 {
            return Err("invalid DNS label length flags".to_string());
        }
        let label_len = len as usize;
        let end = pos + 1 + label_len;
        if end > packet.len() {
            return Err("truncated DNS label".to_string());
        }
        let label = std::str::from_utf8(&packet[pos + 1..end])
            .map_err(|_| "non-UTF8 DNS label".to_string())?;
        labels.push(label.to_ascii_lowercase());
        pos = end;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidate_names_expands_short_and_fqdn_hosts() {
        assert_eq!(
            candidate_names(
                "my-pc",
                Some("corp.example"),
                &["lab.example".to_string(), "corp.example".to_string()]
            ),
            vec!["my-pc.corp.example", "my-pc.lab.example", "my-pc"]
        );
        assert_eq!(
            candidate_names("ws.corp.example", Some("corp.example"), &[]),
            vec!["ws.corp.example"]
        );
    }

    #[test]
    fn parses_compressed_cname_to_a_response() {
        let mut resp = Vec::new();
        // Header: tx_id=0x1234, QR=1 RD=1 RA=1 (0x8180), QD=1, AN=2, NS=0, AR=0
        resp.extend_from_slice(&[0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x02, 0, 0, 0, 0]);
        // Question (offset 12): alias.corp.example IN A
        let qname_offset = resp.len();
        resp.extend_from_slice(b"\x05alias\x04corp\x07example\x00");
        resp.extend_from_slice(&[0x00, 0x01, 0x00, 0x01]);
        // Answer 1: pointer to offset 12, CNAME -> real.corp.example (compressing corp.example at offset 18)
        resp.extend_from_slice(&[
            0xc0,
            qname_offset as u8,
            0x00,
            0x05,
            0x00,
            0x01,
            0,
            0,
            0,
            60,
        ]);
        let cname_start = resp.len() + 2;
        resp.extend_from_slice(&[0x00, 0x07]); // rdlength = 7 (\x04real + 2-byte ptr)
        resp.extend_from_slice(&[4, b'r', b'e', b'a', b'l', 0xc0, (qname_offset + 6) as u8]);
        // Answer 2: pointer to real.corp.example -> A 10.42.7.9
        resp.extend_from_slice(&[
            0xc0,
            cname_start as u8,
            0x00,
            0x01,
            0x00,
            0x01,
            0,
            0,
            0,
            60,
            0x00,
            0x04,
            10,
            42,
            7,
            9,
        ]);

        assert_eq!(
            parse_a_response(0x1234, "alias.corp.example", &resp).unwrap(),
            DnsReply::Found(Ipv4Addr::new(10, 42, 7, 9))
        );
    }

    #[test]
    fn rejects_compression_pointer_loop() {
        let mut resp = vec![0x00, 0x01, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0];
        // Pointer at offset 12 pointing back to offset 12.
        resp.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1]);
        let err = parse_a_response(1, "x.example", &resp).unwrap_err();
        assert!(err.contains("loop"));
    }

    #[test]
    fn rejects_truncated_dns_reply() {
        let resp = [0x00, 0x42, 0x83, 0x80, 0, 0, 0, 0, 0, 0, 0, 0];
        let err = parse_a_response(0x0042, "host.example", &resp).unwrap_err();
        assert!(err.contains("truncated"), "unexpected error: {err}");
    }

    #[test]
    fn rejects_mismatched_question_in_dns_reply() {
        let mut resp = build_a_query(0x5555, "other.corp.example").unwrap();
        resp[2] = 0x81;
        resp[3] = 0x80;
        resp[7] = 1;
        resp.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, 0, 1]);
        let err = parse_a_response(0x5555, "target.corp.example", &resp).unwrap_err();
        assert!(err.contains("question"), "unexpected error: {err}");
    }

    #[test]
    fn rejects_mismatched_question_in_nxdomain_reply() {
        let mut resp = build_a_query(0x5556, "other.corp.example").unwrap();
        resp[2] = 0x81;
        resp[3] = 0x83; // RCODE=3 (NXDOMAIN)
        let err = parse_a_response(0x5556, "target.corp.example", &resp).unwrap_err();
        assert!(err.contains("question"), "unexpected error: {err}");
    }

    #[test]
    fn candidate_names_splits_multiple_default_domains() {
        let names = candidate_names("box", Some("corp.example, ad.example  lab.example"), &[]);
        assert_eq!(
            names,
            vec![
                "box.corp.example",
                "box.ad.example",
                "box.lab.example",
                "box"
            ]
        );
    }
}
