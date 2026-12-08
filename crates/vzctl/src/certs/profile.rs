//! Strict certificate profiles; inspect public DER and verify key/signature identity.
use super::*;
use rcgen::string::{BmpString, UniversalString};
use rcgen::{CustomExtension, DnValue, KeyIdMethod, SerialNumber};
use x509_parser::certificate::X509Certificate;
use x509_parser::der_parser::asn1_rs::{Oid, Tag};
use x509_parser::extensions::{GeneralName, ParsedExtension};
use x509_parser::oid_registry::OID_X509_EXT_SUBJECT_ALT_NAME;
use x509_parser::prelude::parse_x509_certificate;
use x509_parser::x509::X509Name;

pub(super) fn certificate_der(pem_text: &str) -> Result<Vec<u8>, String> {
    pem::parse(pem_text)
        .map(|value| value.into_contents())
        .map_err(|_| "invalid certificate PEM".into())
}

fn supported_extensions(cert: &X509Certificate<'_>) -> Result<(), String> {
    let mut seen = std::collections::BTreeSet::new();
    for extension in cert.extensions() {
        let oid = extension.oid.to_id_string();
        if !seen.insert(oid.clone())
            || !matches!(
                oid.as_str(),
                "2.5.29.14"
                    | "2.5.29.15"
                    | "2.5.29.17"
                    | "2.5.29.19"
                    | "2.5.29.30"
                    | "2.5.29.35"
                    | "2.5.29.37"
            )
        {
            return Err("certificate contains unsupported or duplicate extensions; explicit expert migration required".into());
        }
        if matches!(
            extension.parsed_extension(),
            ParsedExtension::ParseError { .. }
        ) && !matches!(oid.as_str(), "2.5.29.14" | "2.5.29.35")
        {
            return Err(format!("invalid certificate extension {oid}"));
        }
    }
    Ok(())
}

/// True when the certificate carries a critical NameConstraints extension
/// with at least one permitted subtree (F58).
pub(super) fn name_constrained(cert_pem: &str) -> bool {
    let Ok(der) = certificate_der(cert_pem) else {
        return false;
    };
    let Ok((_, cert)) = parse_x509_certificate(&der) else {
        return false;
    };
    cert.extensions().iter().any(|extension| {
        extension.critical
            && matches!(
                extension.parsed_extension(),
                ParsedExtension::NameConstraints(value)
                    if value.permitted_subtrees.as_ref().is_some_and(|subtrees| !subtrees.is_empty())
            )
    })
}

/// Return DNS SANs and descriptors for any non-DNS entries.
pub(super) fn leaf_dns_sans(cert: &X509Certificate<'_>) -> Result<Vec<String>, String> {
    let mut names = Vec::new();
    if let Some(san) = cert
        .subject_alternative_name()
        .map_err(|_| "invalid leaf SANs")?
    {
        for name in &san.value.general_names {
            match name {
                GeneralName::DNSName(dns) => names.push(dns.to_string()),
                other => names.push(format!("{other:?}")),
            }
        }
    }
    Ok(names)
}

pub(super) fn same_leaf_identity(
    old: &X509Certificate<'_>,
    new: &X509Certificate<'_>,
) -> Result<(), String> {
    let sans = |cert: &X509Certificate<'_>| {
        cert.extensions()
            .iter()
            .find(|extension| extension.oid == OID_X509_EXT_SUBJECT_ALT_NAME)
            .map(|extension| (extension.critical, extension.value.to_vec()))
    };
    if old.subject().as_raw() != new.subject().as_raw()
        || old.public_key().raw != new.public_key().raw
        || sans(old) != sans(new)
        || old.validity() != new.validity()
    {
        return Err(
            "upgrade would change leaf subject, public key, SANs or validity; refusing candidate"
                .into(),
        );
    }
    Ok(())
}

/// Serial for an upgraded root, derived from the old certificate so it always
/// differs from the old serial. The macOS keychain keys certificates by
/// issuer and serial; reusing it makes the candidate a duplicate of the old
/// root. Deterministic, positive and DER-minimal (first byte 0x40..=0x7f).
pub(super) fn successor_serial(old_der: &[u8]) -> SerialNumber {
    let mut bytes =
        Sha256::digest([b"vzctl-ca-upgrade:".as_slice(), old_der].concat())[..16].to_vec();
    bytes[0] = (bytes[0] & 0x7f) | 0x40;
    SerialNumber::from(bytes)
}

pub(super) fn same_root_identity(
    old: &X509Certificate<'_>,
    new: &X509Certificate<'_>,
) -> Result<(), String> {
    if old.subject().as_raw() != new.subject().as_raw()
        || old.public_key().raw != new.public_key().raw
        || subject_key_identifier(old) != subject_key_identifier(new)
        || old.validity() != new.validity()
    {
        return Err(
            "upgrade would change root subject, public key, SKI or validity; refusing candidate"
                .into(),
        );
    }
    Ok(())
}

pub(super) fn ca_pair<'a>(
    cert_der: &'a [u8],
    key_pem: &str,
    strict: bool,
) -> Result<(X509Certificate<'a>, KeyPair), String> {
    let (_, cert) = parse_x509_certificate(cert_der).map_err(|_| "invalid CA certificate DER")?;
    supported_extensions(&cert)?;
    let key = KeyPair::from_pem(key_pem).map_err(|_| "invalid CA private key")?;
    if cert.public_key().raw != key.subject_public_key_info() {
        return Err("CA certificate/private key mismatch; refusing replacement".into());
    }
    if cert.subject() != cert.issuer() || cert.verify_signature(None).is_err() {
        return Err("CA must be a valid self-signed root".into());
    }
    if !cert.validity().is_valid() {
        return Err("CA certificate is expired or not yet valid; explicit renewal required".into());
    }
    let basic = cert
        .basic_constraints()
        .map_err(|_| "invalid CA basic constraints")?
        .ok_or("CA basic constraints missing")?;
    if !basic.critical || !basic.value.ca {
        return Err("CA requires critical CA=true basic constraints".into());
    }
    if basic
        .value
        .path_len_constraint
        .is_some_and(|length| length > u32::from(u8::MAX))
    {
        return Err("unsupported CA path length constraint".into());
    }
    if subject_key_identifier(&cert).is_none() {
        return Err("CA subject key identifier missing; cannot preserve root identity".into());
    }
    if strict {
        let usage = cert.key_usage().map_err(|_| "invalid CA key usage")?;
        if !usage.is_some_and(|value| {
            value.critical && value.value.key_cert_sign() && value.value.crl_sign()
        }) {
            return Err("CA profile requires explicit upgrade (critical keyCertSign/cRLSign missing); run `vzctl certs ca upgrade --output <new-private-directory>`, then review and promote the candidate with trust rollout; never use --force".into());
        }
    }
    Ok((cert, key))
}

pub(super) fn leaf_pair<'a>(
    cert_der: &'a [u8],
    key_pem: &str,
    root: &X509Certificate<'_>,
    strict: bool,
) -> Result<(X509Certificate<'a>, KeyPair), String> {
    let (_, cert) = parse_x509_certificate(cert_der).map_err(|_| "invalid leaf certificate DER")?;
    supported_extensions(&cert)?;
    let key = KeyPair::from_pem(key_pem).map_err(|_| "invalid leaf private key")?;
    if cert.public_key().raw != key.subject_public_key_info() {
        return Err("leaf certificate/private key mismatch; refusing replacement".into());
    }
    if cert.issuer() != root.subject() || cert.verify_signature(Some(root.public_key())).is_err() {
        return Err("leaf is not signed by the current root; refusing replacement".into());
    }
    if strict {
        if !cert.validity().is_valid() {
            return Err(
                "leaf certificate is expired or not yet valid; explicit renewal required".into(),
            );
        }
        let aki = cert.extensions().iter().find_map(|extension| {
            if let ParsedExtension::AuthorityKeyIdentifier(value) = extension.parsed_extension() {
                value.key_identifier.as_ref().map(|value| value.0)
            } else {
                None
            }
        });
        if aki.is_none() || aki != subject_key_identifier(root) {
            return Err("leaf authority key identifier missing or mismatched".into());
        }
        if !cert
            .key_usage()
            .map_err(|_| "invalid leaf key usage")?
            .is_some_and(|value| value.value.digital_signature() && !value.value.key_cert_sign())
            || !cert
                .extended_key_usage()
                .map_err(|_| "invalid leaf extended key usage")?
                .is_some_and(|value| value.value.server_auth)
        {
            return Err("leaf requires digitalSignature and serverAuth usage".into());
        }
    }
    Ok((cert, key))
}

fn subject_key_identifier<'a>(cert: &X509Certificate<'a>) -> Option<&'a [u8]> {
    cert.extensions().iter().find_map(|extension| {
        if let ParsedExtension::SubjectKeyIdentifier(value) = extension.parsed_extension() {
            Some(value.0)
        } else {
            None
        }
    })
}

/// Extract certificate identity and retain the specified extensions verbatim.
pub(super) fn reissue_params(
    cert: &X509Certificate<'_>,
    retained_extensions: &[Oid<'_>],
) -> Result<CertificateParams, String> {
    let mut params = CertificateParams::default();
    params.distinguished_name = distinguished_name(cert.subject())?;
    params.not_before = cert.validity().not_before.to_datetime();
    params.not_after = cert.validity().not_after.to_datetime();
    params.serial_number = Some(SerialNumber::from_slice(cert.raw_serial()));
    if let Some(ski) = subject_key_identifier(cert) {
        params.key_identifier_method = KeyIdMethod::PreSpecified(ski.to_vec());
    }
    if let Some(basic) = cert
        .basic_constraints()
        .map_err(|_| "invalid basic constraints")?
    {
        params.is_ca = match (basic.value.ca, basic.value.path_len_constraint) {
            (true, Some(length)) => IsCa::Ca(BasicConstraints::Constrained(
                u8::try_from(length).map_err(|_| "unsupported CA path length constraint")?,
            )),
            (true, None) => IsCa::Ca(BasicConstraints::Unconstrained),
            (false, _) => IsCa::ExplicitNoCa,
        };
    }
    for extension in cert.extensions() {
        if retained_extensions.contains(&extension.oid) {
            let oid = extension
                .oid
                .iter()
                .ok_or("invalid certificate extension OID")?;
            let mut retained = CustomExtension::from_oid_content(
                &oid.collect::<Vec<_>>(),
                extension.value.to_vec(),
            );
            retained.set_criticality(extension.critical);
            params.custom_extensions.push(retained);
        }
    }
    Ok(params)
}

/// Preserve the order and ASN.1 string types of a representable subject.
fn distinguished_name(subject: &X509Name<'_>) -> Result<DistinguishedName, String> {
    let error = "cannot preserve certificate subject";
    let mut name = DistinguishedName::new();
    for rdn in subject.iter_rdn() {
        let mut attributes = rdn.iter();
        let attr = attributes.next().ok_or(error)?;
        let oid = attr.attr_type().iter().ok_or(error)?.collect::<Vec<_>>();
        let kind = DnType::from_oid(&oid);
        if attributes.next().is_some() || name.get(&kind).is_some() {
            return Err(error.into());
        }
        let bytes = attr.as_slice();
        let utf8 = || std::str::from_utf8(bytes).map_err(|_| error);
        let value = match attr.attr_value().header.tag() {
            Tag::BmpString => {
                DnValue::BmpString(BmpString::from_utf16be(bytes.to_vec()).map_err(|_| error)?)
            }
            Tag::Ia5String => DnValue::Ia5String(utf8()?.try_into().map_err(|_| error)?),
            Tag::PrintableString => {
                DnValue::PrintableString(utf8()?.try_into().map_err(|_| error)?)
            }
            Tag::T61String => DnValue::TeletexString(utf8()?.try_into().map_err(|_| error)?),
            Tag::UniversalString => DnValue::UniversalString(
                UniversalString::from_utf32be(bytes.to_vec()).map_err(|_| error)?,
            ),
            Tag::Utf8String => DnValue::Utf8String(utf8()?.to_owned()),
            _ => return Err(error.into()),
        };
        name.push(kind, value);
    }
    Ok(name)
}
