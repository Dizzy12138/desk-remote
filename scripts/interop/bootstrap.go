package main

// For the isolated LAN test. The download contains the short-lived test server's
// public certificate, never a password. The temporary key is used only in RAM.
import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"time"
)

var bootstrapURL, bootstrapPin string

func bootstrap() (server, peer, auth string, err error) {
	bad := errors.New("invalid test coordinator configuration")
	u, err := url.Parse(bootstrapURL)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Port() != "18529" || u.Path != "/join" {
		return "", "", "", bad
	}
	ip, err := netip.ParseAddr(u.Hostname())
	if err != nil || !ip.Is4() || !ip.IsPrivate() {
		return "", "", "", bad
	}
	raw, err := base64.StdEncoding.DecodeString(bootstrapPin)
	if err != nil {
		return "", "", "", bad
	}
	cert, err := x509.ParseCertificate(raw)
	if err != nil {
		return "", "", "", bad
	}
	roots := x509.NewCertPool()
	roots.AddCert(cert)
	tr := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}}
	defer tr.CloseIdleConnections()
	client := http.Client{Transport: tr, Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return bad }}
	req, err := http.NewRequestWithContext(context.Background(), "POST", u.String(), nil)
	if err != nil {
		return "", "", "", bad
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", "", "", err
	}
	defer resp.Body.Close()
	var result struct{ Peer, Key string }
	if resp.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&result) != nil || result.Key == "" {
		return "", "", "", errors.New("temporary enrollment is unavailable")
	}
	address, err := netip.ParseAddr(result.Peer)
	if err != nil || !netip.MustParsePrefix("100.64.0.0/10").Contains(address) {
		return "", "", "", bad
	}
	return "http://" + ip.String() + ":18525", result.Peer, result.Key, nil
}
