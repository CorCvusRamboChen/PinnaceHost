//! Section 1: TLS 1.3 with ALPN `pinnace/1`, both ends presenting a self-signed certificate, each accepting the other
//! by its key alone. Names, dates and chains are never looked at; the handshake signatures are checked by the ring
//! provider.

use std::collections::HashSet;
use std::sync::Arc;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, WebPkiSupportedAlgorithms, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{CertificateError, DigitallySignedStruct, DistinguishedName, PeerIncompatible, SignatureScheme};

use crate::identity::{self, Identity};

pub const ALPN: &[u8] = b"pinnace/1";
/// The name a client puts in its hello. Nobody checks it.
pub const SERVER_NAME: &str = "pinnace";

/// Which peer keys a handshake lets through. A host accepts every client key and decides after the handshake
/// (section 6), so that it can tell a client why it is turned away; a client accepts the key of the host it paired
/// with, or any key while it pairs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AcceptedKeys {
    Any,
    Only(HashSet<String>),
}

impl AcceptedKeys {
    pub fn only<I: IntoIterator<Item = S>, S: Into<String>>(keys: I) -> Self {
        AcceptedKeys::Only(keys.into_iter().map(Into::into).collect())
    }

    fn accepts(&self, key: &str) -> bool {
        match self {
            AcceptedKeys::Any => true,
            AcceptedKeys::Only(keys) => keys.contains(key),
        }
    }
}

pub fn provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

pub fn server_config(identity: &Identity, accepted: AcceptedKeys) -> Result<rustls::ServerConfig, rustls::Error> {
    let provider = provider();
    let verifier = Arc::new(PinnedKeys::new(accepted, &provider));
    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_client_cert_verifier(verifier)
        .with_single_cert(vec![identity.certificate().clone()], identity.rustls_key())?;
    config.alpn_protocols = vec![ALPN.to_vec()];
    Ok(config)
}

pub fn client_config(identity: &Identity, accepted: AcceptedKeys) -> Result<rustls::ClientConfig, rustls::Error> {
    let provider = provider();
    let verifier = Arc::new(PinnedKeys::new(accepted, &provider));
    let mut config = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_client_auth_cert(vec![identity.certificate().clone()], identity.rustls_key())?;
    config.alpn_protocols = vec![ALPN.to_vec()];
    Ok(config)
}

/// The peer's key from the certificates its handshake presented, leaf first.
pub fn peer_key(certificates: Option<&[CertificateDer<'_>]>) -> Result<String, rustls::Error> {
    let leaf = certificates.and_then(<[_]>::first).ok_or(rustls::Error::NoCertificatesPresented)?;
    identity::key_for_certificate(leaf).map_err(certificate_error)
}

/// Fails unless the handshake agreed on `pinnace/1`.
pub fn check_alpn(protocol: Option<&[u8]>) -> Result<(), rustls::Error> {
    if protocol != Some(ALPN) {
        return Err(rustls::Error::NoApplicationProtocol);
    }
    Ok(())
}

#[derive(Debug)]
struct PinnedKeys {
    accepted: AcceptedKeys,
    algorithms: WebPkiSupportedAlgorithms,
}

impl PinnedKeys {
    fn new(accepted: AcceptedKeys, provider: &CryptoProvider) -> Self {
        PinnedKeys { accepted, algorithms: provider.signature_verification_algorithms }
    }

    fn verify(&self, end_entity: &CertificateDer<'_>) -> Result<(), rustls::Error> {
        let key = identity::key_for_certificate(end_entity).map_err(certificate_error)?;
        if !self.accepted.accepts(&key) {
            return Err(rustls::Error::InvalidCertificate(CertificateError::ApplicationVerificationFailure));
        }
        Ok(())
    }
}

fn certificate_error(_error: identity::Error) -> rustls::Error {
    rustls::Error::InvalidCertificate(CertificateError::BadEncoding)
}

/// Only TLS 1.3 is enabled, so no TLS 1.2 signature ever reaches the verifiers.
fn no_tls12() -> Result<HandshakeSignatureValid, rustls::Error> {
    Err(rustls::Error::PeerIncompatible(PeerIncompatible::Tls12NotOffered))
}

impl ServerCertVerifier for PinnedKeys {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        self.verify(end_entity)?;
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        no_tls12()
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

impl ClientCertVerifier for PinnedKeys {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _now: UnixTime,
    ) -> Result<ClientCertVerified, rustls::Error> {
        self.verify(end_entity)?;
        Ok(ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        no_tls12()
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepted_keys() {
        assert!(AcceptedKeys::Any.accepts("anything"));
        let only = AcceptedKeys::only(["a"]);
        assert!(only.accepts("a"));
        assert!(!only.accepts("b"));
    }

    #[test]
    fn verifier_pins_by_key() {
        let identity = Identity::generate().unwrap();
        let provider = provider();
        let pinned = PinnedKeys::new(AcceptedKeys::only([identity.key()]), &provider);
        assert!(pinned.verify(identity.certificate()).is_ok());
        let other = Identity::generate().unwrap();
        assert_eq!(
            pinned.verify(other.certificate()),
            Err(rustls::Error::InvalidCertificate(CertificateError::ApplicationVerificationFailure))
        );
        let garbage = CertificateDer::from(vec![1, 2, 3]);
        assert_eq!(pinned.verify(&garbage), Err(rustls::Error::InvalidCertificate(CertificateError::BadEncoding)));
    }

    #[test]
    fn configs_build_for_tls13_with_alpn() {
        let identity = Identity::generate().unwrap();
        let server = server_config(&identity, AcceptedKeys::Any).unwrap();
        assert_eq!(server.alpn_protocols, vec![ALPN.to_vec()]);
        let client = client_config(&identity, AcceptedKeys::Any).unwrap();
        assert_eq!(client.alpn_protocols, vec![ALPN.to_vec()]);
    }

    #[test]
    fn alpn_check() {
        assert!(check_alpn(Some(b"pinnace/1")).is_ok());
        assert!(check_alpn(Some(b"h2")).is_err());
        assert!(check_alpn(None).is_err());
    }

    #[test]
    fn peer_key_needs_a_certificate() {
        assert_eq!(peer_key(None), Err(rustls::Error::NoCertificatesPresented));
        assert_eq!(peer_key(Some(&[])), Err(rustls::Error::NoCertificatesPresented));
        let identity = Identity::generate().unwrap();
        assert_eq!(peer_key(Some(&[identity.certificate().clone()])).unwrap(), identity.key());
    }
}
