package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"morse/backend/internal/sigstore/rekorv2"
	"morse/backend/internal/sigstore/tuf"
)

// why: witnessK in internal/door/trust.go requires at least 3 distinct witness operators.
const k = 3

const (
	exitShort  = 2
	maxTUFFile = 1 << 20
	maxRoots   = 64
	bundleType = "application/vnd.dev.sigstore.bundle.v0.3+json"
)

type short struct{ why string }

func (s short) Error() string { return s.why }

func main() {
	var err error
	switch {
	case len(os.Args) == 3 && os.Args[1] == "tuf":
		err = fetchTUF(os.Args[2])
	case len(os.Args) == 4 && os.Args[1] == "count":
		err = count(os.Args[2], os.Args[3], os.Getenv("WITNESSES"))
	default:
		err = errors.New("usage: cosignatures tuf <base URL> | cosignatures count <set> <bundle>")
	}
	var s short
	switch {
	case errors.As(err, &s):
		fmt.Fprintln(os.Stderr, "cosignatures:", err)
		os.Exit(exitShort)
	case err != nil:
		fmt.Fprintln(os.Stderr, "cosignatures:", err)
		os.Exit(1)
	}
}

type bundle struct {
	MediaType            string `json:"mediaType"`
	VerificationMaterial struct {
		Certificate struct {
			RawBytes []byte `json:"rawBytes"`
		} `json:"certificate"`
		TlogEntries []json.RawMessage `json:"tlogEntries"`
	} `json:"verificationMaterial"`
	MessageSignature struct {
		MessageDigest struct {
			Algorithm string `json:"algorithm"`
			Digest    []byte `json:"digest"`
		} `json:"messageDigest"`
		Signature []byte `json:"signature"`
	} `json:"messageSignature"`
}

func policy(witnesses string) (rekorv2.WitnessPolicy, error) {
	var parsed []rekorv2.Witness
	for _, line := range strings.Split(strings.TrimSpace(witnesses), "\n") {
		vkey, operator, _ := strings.Cut(strings.TrimSpace(line), " ")
		w, err := rekorv2.ParseWitness(vkey, operator)
		if err != nil {
			return rekorv2.WitnessPolicy{}, fmt.Errorf("WITNESSES: %w", err)
		}
		parsed = append(parsed, w)
	}
	return rekorv2.NewWitnessPolicy(k, parsed...)
}

func count(setPath, bundlePath, witnesses string) error {
	p, err := policy(witnesses)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(bundlePath)
	if err != nil {
		return err
	}
	var b bundle
	if err := json.Unmarshal(raw, &b); err != nil {
		return fmt.Errorf("%s is not a bundle: %w", bundlePath, err)
	}
	if b.MediaType != bundleType {
		return fmt.Errorf("%s is a %q, not a %s", bundlePath, b.MediaType, bundleType)
	}
	if n := len(b.VerificationMaterial.TlogEntries); n != 1 {
		return fmt.Errorf("%s carries %d log entries, not one", bundlePath, n)
	}
	cert, err := x509.ParseCertificate(b.VerificationMaterial.Certificate.RawBytes)
	if err != nil {
		return fmt.Errorf("%s carries no certificate: %w", bundlePath, err)
	}
	digest := b.MessageSignature.MessageDigest
	if digest.Algorithm != "SHA2_256" || len(digest.Digest) != sha256.Size {
		return fmt.Errorf("%s does not sign a SHA2_256 digest", bundlePath)
	}
	setJSON, err := os.ReadFile(setPath)
	if err != nil {
		return err
	}
	var set tuf.Set
	if err := json.Unmarshal(setJSON, &set); err != nil {
		return fmt.Errorf("%s is not a TUF set: %w", setPath, err)
	}
	root, err := tuf.Verify(tuf.SigstoreRoot(), set, cert.NotBefore)
	if err != nil {
		return err
	}
	shards, err := rekorv2.ParseShards(root)
	if err != nil {
		return err
	}
	entry, err := rekorv2.Verify(b.VerificationMaterial.TlogEntries[0], shards, p, rekorv2.At(cert.NotBefore))
	var refusal *rekorv2.Refusal
	if errors.As(err, &refusal) && refusal.Reason == rekorv2.TooFewWitnesses {
		return short{fmt.Sprintf("%s: %v", bundlePath, err)}
	}
	if err != nil {
		return fmt.Errorf("%s: %w", bundlePath, err)
	}
	body := entry.Body()
	if !bytes.Equal(body.Certificate, b.VerificationMaterial.Certificate.RawBytes) || !bytes.Equal(body.Digest[:], digest.Digest) || !bytes.Equal(body.Signature, b.MessageSignature.Signature) {
		return fmt.Errorf("%s: the log entry is not of the bundle's certificate, digest and signature", bundlePath)
	}
	counted := 0
	for _, c := range entry.Checkpoint().Cosigners() {
		when := "after"
		if !c.Time.After(cert.NotAfter) {
			counted++
			when = "at or before"
		}
		fmt.Printf("%s (%s) cosigned at %s, %s the certificate's NotAfter %s\n", c.Name, c.Operator, c.Time.Format(time.RFC3339), when, cert.NotAfter.UTC().Format(time.RFC3339))
	}
	if counted < k {
		return short{fmt.Sprintf("%s: %d of the %d cosignatures needed are at or before the certificate's NotAfter", bundlePath, counted, k)}
	}
	fmt.Printf("%s: %d witnesses cosigned %s entry %d at or before the certificate's NotAfter\n", bundlePath, counted, entry.Origin(), entry.Index())
	return nil
}

func get(base, path string) ([]byte, int, error) {
	client := http.Client{Timeout: 30 * time.Second}
	res, err := client.Get(base + "/" + path)
	if err != nil {
		return nil, 0, err
	}
	defer res.Body.Close()
	body, err := io.ReadAll(io.LimitReader(res.Body, maxTUFFile+1))
	if err == nil && len(body) > maxTUFFile {
		err = fmt.Errorf("%s is over %d bytes", path, maxTUFFile)
	}
	return body, res.StatusCode, err
}

func getOK(base, path string) ([]byte, error) {
	body, status, err := get(base, path)
	if err == nil && status != http.StatusOK {
		err = fmt.Errorf("%s answered %d", path, status)
	}
	return body, err
}

type meta struct {
	Signed struct {
		Version int64 `json:"version"`
		Meta    map[string]struct {
			Version int64 `json:"version"`
		} `json:"meta"`
		Targets map[string]struct {
			Hashes map[string]string `json:"hashes"`
		} `json:"targets"`
	} `json:"signed"`
}

func parse(name string, b []byte) (meta, error) {
	var m meta
	if err := json.Unmarshal(b, &m); err != nil {
		return m, fmt.Errorf("%s: %w", name, err)
	}
	return m, nil
}

func fetchTUF(base string) error {
	embedded, err := parse("the embedded root", tuf.SigstoreRoot())
	if err != nil {
		return err
	}
	var set tuf.Set
	for v := embedded.Signed.Version + 1; ; v++ {
		if v > embedded.Signed.Version+maxRoots {
			return fmt.Errorf("more than %d roots follow the embedded one", maxRoots)
		}
		root, status, err := get(base, strconv.FormatInt(v, 10)+".root.json")
		if err != nil {
			return err
		}
		if status == http.StatusNotFound {
			break
		}
		if status != http.StatusOK {
			return fmt.Errorf("%d.root.json answered %d", v, status)
		}
		set.Roots = append(set.Roots, root)
	}
	if set.Timestamp, err = getOK(base, "timestamp.json"); err != nil {
		return err
	}
	timestamp, err := parse("timestamp.json", set.Timestamp)
	if err != nil {
		return err
	}
	if set.Snapshot, err = getOK(base, strconv.FormatInt(timestamp.Signed.Meta["snapshot.json"].Version, 10)+".snapshot.json"); err != nil {
		return err
	}
	snapshot, err := parse("snapshot.json", set.Snapshot)
	if err != nil {
		return err
	}
	if set.Targets, err = getOK(base, strconv.FormatInt(snapshot.Signed.Meta["targets.json"].Version, 10)+".targets.json"); err != nil {
		return err
	}
	targets, err := parse("targets.json", set.Targets)
	if err != nil {
		return err
	}
	hash := targets.Signed.Targets["trusted_root.json"].Hashes["sha256"]
	if sum, err := hex.DecodeString(hash); err != nil || len(sum) != sha256.Size {
		return errors.New("targets.json lists no sha256 for trusted_root.json")
	}
	if set.TrustedRoot, err = getOK(base, "targets/"+hash+".trusted_root.json"); err != nil {
		return err
	}
	if sum := sha256.Sum256(set.TrustedRoot); hex.EncodeToString(sum[:]) != hash {
		return errors.New("trusted_root.json does not hash to the sha256 targets.json lists")
	}
	return json.NewEncoder(os.Stdout).Encode(set)
}
