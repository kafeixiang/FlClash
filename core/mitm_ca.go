package core

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	lru "github.com/hashicorp/golang-lru/v2"
	C "github.com/metacubex/mihomo/constant"
)

const (
	mitmDirName        = "mitm"
	mitmCACertFileName = "ca.crt"
	mitmCAKeyFileName  = "ca.key"
	mitmLeafCacheSize  = 256
)

type MitmCertificate struct {
	PEM         string `json:"pem"`
	Fingerprint string `json:"fingerprint"`
	Subject     string `json:"subject"`
	NotBefore   string `json:"not-before"`
	NotAfter    string `json:"not-after"`
}

type MitmIssueCertParams struct {
	Host string `json:"host"`
}

type mitmCAState struct {
	mu          sync.RWMutex
	dir         string
	cert        *x509.Certificate
	key         crypto.Signer
	certPEM     []byte
	info        *MitmCertificate
	leafCache   *lru.Cache[string, *cachedLeaf]
	leafKeyOnce sync.Once
	leafKey     *ecdsa.PrivateKey
}

type cachedLeaf struct {
	tlsCert   *tls.Certificate
	certPEM   string
	notAfter  time.Time
	caFprint  string
}

func newMitmCAState() *mitmCAState {
	cache, _ := lru.New[string, *cachedLeaf](mitmLeafCacheSize)
	return &mitmCAState{
		leafCache: cache,
	}
}

func (s *mitmCAState) stateDir() string {
	s.mu.RLock()
	dir := s.dir
	s.mu.RUnlock()
	if dir != "" {
		return dir
	}
	return filepath.Join(C.Path.HomeDir(), mitmDirName)
}

func (s *mitmCAState) setDirForTest(dir string) {
	s.mu.Lock()
	s.dir = dir
	s.cert = nil
	s.key = nil
	s.certPEM = nil
	s.info = nil
	s.leafCache.Purge()
	s.mu.Unlock()
}

func (s *mitmCAState) loadLocked() error {
	dir := s.dir
	if dir == "" {
		dir = filepath.Join(C.Path.HomeDir(), mitmDirName)
	}
	certPath := filepath.Join(dir, mitmCACertFileName)
	keyPath := filepath.Join(dir, mitmCAKeyFileName)

	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.cert = nil
			s.key = nil
			s.certPEM = nil
			s.info = nil
			return nil
		}
		return err
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.cert = nil
			s.key = nil
			s.certPEM = nil
			s.info = nil
			return nil
		}
		return err
	}

	certBlock, _ := pem.Decode(certPEM)
	if certBlock == nil {
		return errors.New("invalid MITM CA certificate PEM")
	}
	cert, err := x509.ParseCertificate(certBlock.Bytes)
	if err != nil {
		return fmt.Errorf("parse MITM CA certificate: %w", err)
	}
	keyBlock, _ := pem.Decode(keyPEM)
	if keyBlock == nil {
		return errors.New("invalid MITM CA private key PEM")
	}
	signer, err := parsePrivateKey(keyBlock.Bytes)
	if err != nil {
		return fmt.Errorf("parse MITM CA key: %w", err)
	}

	s.cert = cert
	s.key = signer
	s.certPEM = certPEM
	s.info = buildMitmCertInfo(cert, certPEM)
	return nil
}

func parsePrivateKey(der []byte) (crypto.Signer, error) {
	if k, err := x509.ParsePKCS8PrivateKey(der); err == nil {
		if signer, ok := k.(crypto.Signer); ok {
			return signer, nil
		}
	}
	if k, err := x509.ParseECPrivateKey(der); err == nil {
		return k, nil
	}
	if k, err := x509.ParsePKCS1PrivateKey(der); err == nil {
		return k, nil
	}
	return nil, errors.New("unsupported private key format")
}

func formatSHA256Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	parts := make([]string, len(sum))
	for i, b := range sum {
		parts[i] = fmt.Sprintf("%02X", b)
	}
	return strings.Join(parts, ":")
}

func buildMitmCertInfo(cert *x509.Certificate, certPEM []byte) *MitmCertificate {
	subject := cert.Subject.CommonName
	if subject == "" {
		subject = cert.Subject.String()
	}
	return &MitmCertificate{
		PEM:         string(certPEM),
		Fingerprint: formatSHA256Fingerprint(cert.Raw),
		Subject:     subject,
		NotBefore:   cert.NotBefore.UTC().Format(time.RFC3339),
		NotAfter:    cert.NotAfter.UTC().Format(time.RFC3339),
	}
}

func (s *mitmCAState) Get() (*MitmCertificate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.info == nil {
		if err := s.loadLocked(); err != nil {
			return nil, err
		}
	}
	if s.info == nil {
		return nil, nil
	}
	cp := *s.info
	return &cp, nil
}

func (s *mitmCAState) Generate() (*MitmCertificate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate CA key: %w", err)
	}
	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return nil, fmt.Errorf("generate CA serial: %w", err)
	}
	var suffix [4]byte
	_, _ = rand.Read(suffix[:])
	tag := strings.ToUpper(hex.EncodeToString(suffix[:]))
	cn := "FlClash CA " + tag

	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   cn,
			Organization: []string{"FlClash"},
		},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.AddDate(10, 0, 0),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLenZero:        true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return nil, fmt.Errorf("create CA certificate: %w", err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, fmt.Errorf("parse created CA certificate: %w", err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return nil, fmt.Errorf("marshal CA key: %w", err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})

	dir := s.dir
	if dir == "" {
		dir = filepath.Join(C.Path.HomeDir(), mitmDirName)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create MITM directory: %w", err)
	}
	if err := writeFileAtomically(filepath.Join(dir, mitmCACertFileName), certPEM, 0o600); err != nil {
		return nil, fmt.Errorf("write CA certificate: %w", err)
	}
	if err := writeFileAtomically(filepath.Join(dir, mitmCAKeyFileName), keyPEM, 0o600); err != nil {
		return nil, fmt.Errorf("write CA key: %w", err)
	}

	s.cert = cert
	s.key = priv
	s.certPEM = certPEM
	s.info = buildMitmCertInfo(cert, certPEM)
	s.leafCache.Purge()

	cp := *s.info
	return &cp, nil
}

func writeFileAtomically(path string, data []byte, perm os.FileMode) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (s *mitmCAState) getLeafKey() (*ecdsa.PrivateKey, error) {
	var genErr error
	s.leafKeyOnce.Do(func() {
		s.leafKey, genErr = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	})
	if genErr != nil {
		return nil, genErr
	}
	if s.leafKey == nil {
		return ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	}
	return s.leafKey, nil
}

func (s *mitmCAState) issueLeaf(host string) (*tls.Certificate, string, error) {
	cleanHost := strings.TrimSpace(host)
	if h, _, err := net.SplitHostPort(cleanHost); err == nil {
		cleanHost = h
	}
	cleanHost = strings.Trim(cleanHost, "[]")
	cleanHost = strings.TrimSuffix(strings.ToLower(cleanHost), ".")
	if cleanHost == "" {
		return nil, "", &MethodError{Code: "invalid_arguments", Message: "host is empty"}
	}

	s.mu.Lock()
	if s.cert == nil || s.key == nil {
		if err := s.loadLocked(); err != nil {
			s.mu.Unlock()
			return nil, "", err
		}
	}
	caCert := s.cert
	caKey := s.key
	caInfo := s.info
	s.mu.Unlock()

	if caCert == nil || caKey == nil || caInfo == nil {
		return nil, "", &MethodError{Code: "mitm_no_ca", Message: "MITM CA certificate is not generated"}
	}

	now := time.Now().UTC()
	if cached, ok := s.leafCache.Get(cleanHost); ok {
		if cached.caFprint == caInfo.Fingerprint && cached.notAfter.After(now.Add(24*time.Hour)) {
			return cached.tlsCert, cached.certPEM, nil
		}
	}

	leafKey, err := s.getLeafKey()
	if err != nil {
		return nil, "", fmt.Errorf("generate leaf key: %w", err)
	}
	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return nil, "", fmt.Errorf("generate leaf serial: %w", err)
	}

	notAfter := now.AddDate(0, 0, 365)
	if notAfter.After(caCert.NotAfter) {
		notAfter = caCert.NotAfter
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   cleanHost,
			Organization: []string{"FlClash"},
		},
		NotBefore:             now.Add(-1 * time.Hour),
		NotAfter:              notAfter,
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	if ip := net.ParseIP(cleanHost); ip != nil {
		tmpl.IPAddresses = []net.IP{ip}
	} else {
		tmpl.DNSNames = []string{cleanHost}
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		return nil, "", fmt.Errorf("sign leaf certificate: %w", err)
	}
	leafCert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, "", fmt.Errorf("parse signed leaf certificate: %w", err)
	}
	leafPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	tlsCert := &tls.Certificate{
		Certificate: [][]byte{der, caCert.Raw},
		PrivateKey:  leafKey,
		Leaf:        leafCert,
	}
	s.leafCache.Add(cleanHost, &cachedLeaf{
		tlsCert:  tlsCert,
		certPEM:  leafPEM,
		notAfter: notAfter,
		caFprint: caInfo.Fingerprint,
	})
	return tlsCert, leafPEM, nil
}

func (s *mitmCAState) IssuePEM(host string) (string, error) {
	_, pemStr, err := s.issueLeaf(host)
	return pemStr, err
}

func (s *mitmCAState) Fingerprint() string {
	info, err := s.Get()
	if err != nil || info == nil {
		return ""
	}
	return info.Fingerprint
}
