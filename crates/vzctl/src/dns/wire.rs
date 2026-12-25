//! DNS wire protocol: build queries, parse responses (RFC 1035 subset)
//! and run a single UDP query against the host listener.
use super::*;
use crate::exit::{EXIT_DNS_QUERY, EXIT_INVALID_INPUT};
use crate::failure::Failure;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum QueryType {
    A,
    Aaaa,
    Ptr,
}

impl QueryType {
    pub(super) fn code(self) -> u16 {
        match self {
            Self::A => 1,
            Self::Aaaa => 28,
            Self::Ptr => 12,
        }
    }

    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::A => "A",
            Self::Aaaa => "AAAA",
            Self::Ptr => "PTR",
        }
    }
}

#[derive(Debug, Eq, PartialEq)]
pub(super) struct DnsAnswer {
    pub(super) name: String,
    pub(super) record_type: String,
    pub(super) class: String,
    pub(super) ttl: u32,
    pub(super) data: String,
}

#[derive(Debug, Eq, PartialEq)]
pub(super) struct QueryResponse {
    pub(super) name: String,
    pub(super) query_type: QueryType,
    pub(super) server: String,
    pub(super) rcode: u8,
    pub(super) authoritative: bool,
    pub(super) truncated: bool,
    pub(super) answers: Vec<DnsAnswer>,
}

pub(super) fn execute_query(
    name: &str,
    query_type: QueryType,
    server: &str,
) -> Result<QueryResponse, Failure> {
    let canonical_name = validate_query_name(name)?;
    let server_address = server.parse::<SocketAddr>().map_err(|_| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid DNS server {server}; expected IP:port"),
        )
    })?;
    if server_address.port() == 0 {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid DNS server {server}; port must be greater than zero"),
        ));
    }
    let transaction_id = transaction_id();
    let request = build_query(transaction_id, &canonical_name, query_type);
    let response = udp_exchange(server_address, &request)
        .map_err(|(operation, error)| dns_query_failure(server, operation, error))?;
    parse_response(
        &response,
        transaction_id,
        &canonical_name,
        query_type,
        server,
    )
}

/// Sends one datagram and waits for one answer. Errors name the failed step.
pub(super) fn udp_exchange(
    address: SocketAddr,
    request: &[u8],
) -> Result<Vec<u8>, (&'static str, io::Error)> {
    let step = |operation| move |error| (operation, error);
    let bind_address = match address.ip() {
        IpAddr::V4(_) => "0.0.0.0:0",
        IpAddr::V6(_) => "[::]:0",
    };
    let socket = UdpSocket::bind(bind_address).map_err(step("create UDP socket"))?;
    socket
        .set_read_timeout(Some(DNS_TIMEOUT))
        .map_err(step("set UDP timeout"))?;
    socket
        .connect(address)
        .map_err(step("connect UDP socket"))?;
    socket.send(request).map_err(step("send UDP query"))?;
    let mut buffer = vec![0_u8; u16::MAX as usize];
    let count = socket
        .recv(&mut buffer)
        .map_err(step("receive UDP response"))?;
    buffer.truncate(count);
    Ok(buffer)
}

fn validate_query_name(name: &str) -> Result<String, Failure> {
    let canonical = name.trim_end_matches('.').to_ascii_lowercase();
    let valid = !canonical.is_empty()
        && canonical.len() <= 253
        && canonical.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
        });
    if valid {
        Ok(canonical)
    } else {
        Err(Failure::new(
            EXIT_INVALID_INPUT,
            "DNS name must contain non-empty ASCII labels of at most 63 characters",
        ))
    }
}

pub(super) fn transaction_id() -> u16 {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .subsec_nanos();
    (nanos as u16) ^ (std::process::id() as u16)
}

pub(super) fn build_query(transaction_id: u16, name: &str, query_type: QueryType) -> Vec<u8> {
    let mut packet = Vec::with_capacity(DNS_HEADER_LENGTH + name.len() + 6);
    append_u16(&mut packet, transaction_id);
    append_u16(&mut packet, 0x0100);
    append_u16(&mut packet, 1);
    append_u16(&mut packet, 0);
    append_u16(&mut packet, 0);
    append_u16(&mut packet, 0);
    for label in name.split('.') {
        packet.push(label.len() as u8);
        packet.extend_from_slice(label.as_bytes());
    }
    packet.push(0);
    append_u16(&mut packet, query_type.code());
    append_u16(&mut packet, 1);
    packet
}

pub(super) fn parse_response(
    packet: &[u8],
    transaction_id: u16,
    query_name: &str,
    query_type: QueryType,
    server: &str,
) -> Result<QueryResponse, Failure> {
    if packet.len() < DNS_HEADER_LENGTH {
        return Err(protocol_failure(
            server,
            "response is shorter than DNS header",
        ));
    }
    if read_u16(packet, 0) != Some(transaction_id) {
        return Err(protocol_failure(
            server,
            "response transaction ID does not match",
        ));
    }
    let flags = read_u16(packet, 2).expect("header length checked");
    if flags & 0x8000 == 0 {
        return Err(protocol_failure(server, "packet is not a DNS response"));
    }
    let question_count = read_u16(packet, 4).expect("header length checked") as usize;
    let answer_count = read_u16(packet, 6).expect("header length checked") as usize;
    if question_count != 1 {
        return Err(protocol_failure(
            server,
            "response must contain exactly one question",
        ));
    }
    let mut offset = DNS_HEADER_LENGTH;
    let response_name = decode_name(packet, &mut offset)?;
    let response_type = read_u16(packet, offset)
        .ok_or_else(|| protocol_failure(server, "truncated response question type"))?;
    let response_class = read_u16(packet, offset + 2)
        .ok_or_else(|| protocol_failure(server, "truncated response question class"))?;
    checked_advance(packet, &mut offset, 4, server)?;
    if response_name.to_ascii_lowercase() != query_name
        || response_type != query_type.code()
        || response_class != 1
    {
        return Err(protocol_failure(
            server,
            "response question does not match query",
        ));
    }

    let mut answers = Vec::with_capacity(answer_count);
    for _ in 0..answer_count {
        let name = decode_name(packet, &mut offset)?;
        let record_type = read_u16(packet, offset)
            .ok_or_else(|| protocol_failure(server, "truncated answer type"))?;
        let class = read_u16(packet, offset + 2)
            .ok_or_else(|| protocol_failure(server, "truncated answer class"))?;
        let ttl = read_u32(packet, offset + 4)
            .ok_or_else(|| protocol_failure(server, "truncated answer TTL"))?;
        let data_length = read_u16(packet, offset + 8)
            .ok_or_else(|| protocol_failure(server, "truncated answer length"))?
            as usize;
        checked_advance(packet, &mut offset, 10, server)?;
        let data_offset = offset;
        checked_advance(packet, &mut offset, data_length, server)?;
        let data = decode_record_data(packet, data_offset, data_length, record_type, server)?;
        answers.push(DnsAnswer {
            name,
            record_type: record_type_name(record_type),
            class: if class == 1 {
                "IN".to_string()
            } else {
                class.to_string()
            },
            ttl,
            data,
        });
    }

    Ok(QueryResponse {
        name: query_name.to_string(),
        query_type,
        server: server.to_string(),
        rcode: (flags & 0x000f) as u8,
        authoritative: flags & 0x0400 != 0,
        truncated: flags & 0x0200 != 0,
        answers,
    })
}

fn decode_name(packet: &[u8], offset: &mut usize) -> Result<String, Failure> {
    let mut labels = Vec::new();
    let mut cursor = *offset;
    let mut jumped = false;
    let mut jumps = 0;
    loop {
        let length = *packet
            .get(cursor)
            .ok_or_else(|| protocol_failure("DNS response", "truncated name"))?;
        if length == 0 {
            if !jumped {
                *offset = cursor + 1;
            }
            return Ok(labels.join("."));
        }
        if length & 0xc0 == 0xc0 {
            let next = *packet
                .get(cursor + 1)
                .ok_or_else(|| protocol_failure("DNS response", "truncated name pointer"))?;
            if !jumped {
                *offset = cursor + 2;
            }
            cursor = (usize::from(length & 0x3f) << 8) | usize::from(next);
            jumped = true;
            jumps += 1;
            if jumps > packet.len() {
                return Err(protocol_failure("DNS response", "name pointer loop"));
            }
            continue;
        }
        if length & 0xc0 != 0 || length > 63 {
            return Err(protocol_failure("DNS response", "invalid name label"));
        }
        let start = cursor + 1;
        let end = start + usize::from(length);
        let label = packet
            .get(start..end)
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .ok_or_else(|| protocol_failure("DNS response", "invalid name label data"))?;
        labels.push(label.to_string());
        cursor = end;
        if !jumped {
            *offset = cursor;
        }
    }
}

fn decode_record_data(
    packet: &[u8],
    offset: usize,
    length: usize,
    record_type: u16,
    server: &str,
) -> Result<String, Failure> {
    let bytes = packet
        .get(offset..offset + length)
        .ok_or_else(|| protocol_failure(server, "truncated answer data"))?;
    match (record_type, length) {
        (1, 4) => Ok(Ipv4Addr::new(bytes[0], bytes[1], bytes[2], bytes[3]).to_string()),
        (28, 16) => {
            let octets: [u8; 16] = bytes
                .try_into()
                .map_err(|_| protocol_failure(server, "invalid AAAA answer"))?;
            Ok(Ipv6Addr::from(octets).to_string())
        }
        (2 | 5 | 12, _) => {
            let mut name_offset = offset;
            decode_name(packet, &mut name_offset)
        }
        _ => Ok(hex::encode(bytes)),
    }
}

fn checked_advance(
    packet: &[u8],
    offset: &mut usize,
    count: usize,
    server: &str,
) -> Result<(), Failure> {
    let end = offset
        .checked_add(count)
        .filter(|end| *end <= packet.len())
        .ok_or_else(|| protocol_failure(server, "truncated DNS response"))?;
    *offset = end;
    Ok(())
}

fn read_u16(packet: &[u8], offset: usize) -> Option<u16> {
    Some(u16::from_be_bytes(
        packet.get(offset..offset + 2)?.try_into().ok()?,
    ))
}

fn read_u32(packet: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_be_bytes(
        packet.get(offset..offset + 4)?.try_into().ok()?,
    ))
}

pub(super) fn append_u16(packet: &mut Vec<u8>, value: u16) {
    packet.extend_from_slice(&value.to_be_bytes());
}

fn record_type_name(record_type: u16) -> String {
    match record_type {
        1 => "A".to_string(),
        2 => "NS".to_string(),
        5 => "CNAME".to_string(),
        12 => "PTR".to_string(),
        28 => "AAAA".to_string(),
        value => format!("TYPE{value}"),
    }
}

pub(super) fn rcode_name(rcode: u8) -> &'static str {
    match rcode {
        0 => "NOERROR",
        1 => "FORMERR",
        2 => "SERVFAIL",
        3 => "NXDOMAIN",
        4 => "NOTIMP",
        5 => "REFUSED",
        _ => "UNKNOWN",
    }
}

fn dns_query_failure(server: &str, operation: &str, error: io::Error) -> Failure {
    Failure::new(EXIT_DNS_QUERY, format!("{operation} via {server}: {error}"))
}

fn protocol_failure(server: &str, message: &str) -> Failure {
    Failure::new(
        EXIT_DNS_QUERY,
        format!("invalid DNS response from {server}: {message}"),
    )
}
