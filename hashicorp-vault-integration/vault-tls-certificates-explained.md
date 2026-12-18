# Vault & Jenkins TLS Certificates Explained

This note explains **how TLS certificates work** between Jenkins and HashiCorp Vault in [README.md](./README.md#verifying-the-vault-tls-certificate), starting from the basics and mapping directly to the commands used on both servers.

---

## 1. Why Do We Need Certificates?

When Jenkins talks to Vault over `https://<VAULT_IP>:8200`, HTTPS does two jobs:

1. **Encryption:** Scrambles the network traffic so nobody can intercept AppRole credentials (`role_id` / `secret_id`) or fetched secrets in transit.
2. **Identity Verification:** Proves to Jenkins that the server answering at `<VAULT_IP>:8200` is genuinely your Vault server and not an impostor.

To prove its identity, Vault presents a digital ID card (**TLS certificate**) during the connection handshake.

---

## 2. The "Passport Office" Model (CA vs. Server Certificate)

Your Vault setup uses a **two-tier private PKI** stored on the Vault server (typically under `/opt/vault/tls/`):

| Component | Files on Vault | Passport Analogy | Shared with Jenkins? |
|---|---|---|---|
| **Root CA** | `ca.crt` (public)<br>`ca.key` (private) | **Passport Office**<br>`ca.key` = secret stamp<br>`ca.crt` = public verification badge | **Only `ca.crt`** is copied to Jenkins.<br>`ca.key` never leaves Vault. |
| **Vault Server (Leaf)** | `tls.crt` (`tls_cert_file`)<br>`tls.key` (`tls_key_file`) | **Vault's Passport**<br>`tls.crt` = stamped ID with Vault's IPs<br>`tls.key` = secret proof of ownership | `tls.crt` is sent automatically during TLS handshake.<br>`tls.key` never leaves Vault. |

### Why two keypairs instead of one?
- If Jenkins trusts the **Root CA (`ca.crt`)**, you can rotate or reissue Vault's server certificate (`tls.crt`) whenever an IP changes or the cert expires—and Jenkins will automatically trust the new `tls.crt` without needing to re-import anything on Jenkins.

---

## 3. Why Jenkins Fails by Default (`PKIX` & `SAN` Errors)

Public websites (like `https://google.com`) have certificates signed by well-known public CAs (DigiCert, Let's Encrypt, etc.) that Java and browsers already trust out of the box.

Because your Vault server uses a **private Root CA (`ca.crt`)**, Jenkins's Java runtime (JVM) checks two things during the TLS handshake and can fail on either:

1. **Trust Chain Check ("Who stamped this passport?")**
   - Java checks its built-in truststore (`/etc/ssl/certs/java/cacerts`).
   - Because your private `ca.crt` isn't in `cacerts` by default, Java fails with:
     `PKIX path building failed: unable to find valid certification path to requested target`
2. **Identity / SAN Check ("Does the IP on the passport match the URL?")**
   - Java compares the `<VAULT_IP>` in `vaultUrl` against the **Subject Alternative Name (SAN)** list embedded inside `tls.crt`.
   - Modern TLS clients ignore `CN` and require a matching SAN. If your cloud VM restarted and got a new public IP, `tls.crt` still holds the old IP, so verification fails.

---

## 4. What Each Step in `README.md` Does

### A. Inspecting & Diagnosing the Certificate

- **Check what Vault is currently serving over the network:**
  ```bash
  echo | openssl s_client -connect <VAULT_IP>:8200 2>/dev/null | openssl x509 -noout -subject -issuer -ext subjectAltName
  ```
  Prints the **live** certificate Vault is serving in memory (`issuer` = who signed it; `subjectAltName` = allowed IPs/DNS names).
- **Check the certificate file on disk against the CA:**
  ```bash
  sudo openssl verify -CAfile <CA_CERT_FILE> <TLS_CERT_FILE>
  ```
  Confirms `tls.crt` was actually signed by `ca.crt`.
- **Test end-to-end TLS from the CLI without modifying system truststores:**
  ```bash
  curl -i --cacert <CA_CERT_FILE> https://<VAULT_IP>:8200/v1/sys/health
  ```

### B. Part 1 (On Vault Server): Reissuing Vault's Server Certificate

Needed whenever Vault's IP/hostname changes or `tls.crt` expires. You keep the existing `tls.key` and Root CA (`ca.crt` / `ca.key`) and generate a new `tls.crt`:

1. **`vault-ext.cnf`** — Defines X.509 v3 extensions for the new certificate:
   - `basicConstraints=CA:FALSE` + `extendedKeyUsage = serverAuth`: Marks this as a leaf TLS server certificate (not a CA).
   - `subjectAltName = IP:127.0.0.1,IP:<VAULT_PRIVATE_IP>,IP:<VAULT_PUBLIC_IP>`: Whitelists every IP/DNS name Jenkins or local tools connect to.
2. **Generate a CSR (Certificate Signing Request):**
   ```bash
   sudo openssl req -new -key <TLS_KEY_FILE> -subj "/CN=<VAULT_PUBLIC_IP>" -out vault.csr
   ```
   Creates the "passport application" (`vault.csr`) backed by Vault's existing private key (`tls.key`).
3. **Sign the CSR with your Root CA:**
   ```bash
   sudo openssl x509 -req -in vault.csr -CA <CA_CERT_FILE> -CAkey <CA_KEY_FILE> -CAcreateserial \
     -out <TLS_CERT_FILE> -days 365 -sha256 -extfile vault-ext.cnf
   ```
   Signs `vault.csr` using `ca.crt` + `ca.key` and writes the updated server certificate to `<TLS_CERT_FILE>` (`tls.crt`).
   *(Always pass `ca.crt` to `-CA`, never `tls.crt`.)*
4. **Restart Vault:**
   ```bash
   sudo systemctl restart vault
   ```
   Vault loads `tls_cert_file` from disk at startup, so a restart is required to serve the new certificate (and unseal Vault afterward if auto-unseal is not configured).

### C. Part 2 (On Jenkins Server): Trusting the Root CA in Java

1. **Copy `ca.crt` from Vault to Jenkins** (e.g., `/tmp/vault-root-ca.crt`). Never copy `ca.key` or `tls.key`.
2. **Import `ca.crt` into Jenkins's JVM `cacerts`:**
   ```bash
   sudo keytool -importcert -noprompt -trustcacerts \
     -alias vault-root-ca \
     -file /tmp/vault-root-ca.crt \
     -keystore /etc/ssl/certs/java/cacerts \
     -storepass changeit
   ```
   - **Why `keytool` instead of only Linux CA certs?** Jenkins runs inside the JVM, which reads Java's `cacerts` truststore rather than the Linux OS truststore (`/etc/ssl/certs`).
   - Optionally running `update-ca-certificates` after copying to `/usr/local/share/ca-certificates/vault-root-ca.crt` is only for OS CLI tools like `curl` so they trust Vault without `--cacert`.
3. **Restart Jenkins:**
   ```bash
   sudo systemctl restart jenkins
   ```
   The JVM loads `cacerts` into memory once at startup, so Jenkins must restart to pick up the new CA.

---

## 5. End-to-End TLS Handshake Flow

```text
Jenkins (JVM)                                       Vault Server (:8200)
-------------                                       --------------------
1. Calls https://<VAULT_PUBLIC_IP>:8200  -------->  2. Sends tls.crt & proves
                                                       ownership of tls.key
3. Verifies two things:
   a) Is tls.crt signed by a CA in cacerts?  -> YES (ca.crt imported via keytool)
   b) Is <VAULT_PUBLIC_IP> in tls.crt SANs?  -> YES (set in vault-ext.cnf)
4. Encrypted HTTPS tunnel established!   <------->  5. AppRole login & secrets sent safely
```

---

## 6. `Jenkinsfile` Configuration Note

In [Jenkinsfile](./Jenkinsfile), passing a `configuration: [...]` map to `withVault` overrides the global settings under **Manage Jenkins → System → Vault Plugin**:
- Once `ca.crt` is imported into `cacerts` and `tls.crt` includes the right SAN IP, uncheck **Skip SSL verification** in the global UI **and** ensure `skipSslVerification: true` is not present in `Jenkinsfile`.
- For temporary lab environments where TLS verification is intentionally bypassed, `skipSslVerification: true` must be set inside `Jenkinsfile`'s `configuration` map (checking it only in the global UI is overridden by `Jenkinsfile`).
